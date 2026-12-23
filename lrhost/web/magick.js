// Runs an ImageMagick command line in WebAssembly, synchronously (inside a worker or node). A fresh instance per command.
/** make: the Emscripten module factory (im.mjs). bytes: im.wasm. Returns run(args, files Map) -> {code,stdout,stderr,read}. */
export async function loadMagick(make,bytes){const mod=bytes instanceof WebAssembly.Module?bytes:await WebAssembly.compile(bytes),fresh=async()=>{const io={out:[],err:[]};const M=await make({noInitialRun:true,thisProgram:'magick',print:t=>io.out.push(t),printErr:t=>io.err.push(t),instantiateWasm:(info,done)=>{WebAssembly.instantiate(mod,info).then(i=>done(i,mod));return{}}});return{M,io}}
  let next=await fresh()          // one spare instance is always ready, so a run itself never has to wait
  const run=(args,files)=>{const{M,io}=next;next=null;fresh().then(n=>next=n);let code=0;const dir=p=>{let d='';for(const s of p.split('/').slice(1,-1)){d+='/'+s;try{M.FS.mkdir(d)}catch{}}}
    for(const[p,b]of files){dir(p);M.FS.writeFile(p,b)}for(const a of args)if(a[0]==='/')dir(a)
    try{code=M.callMain(args)|0;M._fflush(0)}catch(e){if(e?.status!==undefined)code=e.status;else{io.err.push(String(e?.stack||e));code=1}}
    return{code,stdout:io.out.join('\n')+(io.out.length?'\n':''),stderr:io.err.join('\n'),read:p=>M.FS.readFile(p)}}
  run.ready=()=>!!next;return run}
/** Split a shell command into words, "> file" and "2> file". Enough for plug-in helper calls; no pipes. */
export function parseCommand(c){const w=[],re={};let i=0,to=null;while(i<c.length){if(/\s/.test(c[i])){i++;continue}let m;if((m=/^(2?)>\s*/.exec(c.slice(i)))){to=m[1]?'err':'out';i+=m[0].length;continue}
  let s='';while(i<c.length&&!/\s/.test(c[i])&&c[i]!=='>'){const q=c[i];if(q==="'"){const e=c.indexOf("'",i+1);s+=c.slice(i+1,e);i=e+1}else if(q==='"'){i++;while(c[i]!=='"'){if(c[i]==='\\'&&/["\\$`]/.test(c[i+1]))i++;s+=c[i++]}i++}else if(q==='\\'){s+=c[i+1];i+=2}else{s+=q;i++}}
  if(to){re[to]=s;to=null}else w.push(s)}return{args:w,...re}}

/** Lightroom's plug-in asks for several independent readings of one picture in a single command:
 *  <load, prepare, -write mpr:X +delete> ( mpr:X ... -write info: +delete ) ( mpr:X ... ) <rest>. Returns the same work as separate commands, or null when the shape is different. */
export function split(a){const w=a.findIndex((t,i)=>t==='-write'&&/^mpr:/.test(a[i+1])&&a[i+2]==='+delete');if(w<0)return null;const x=a[w+1],head=a.slice(0,w+3),parts=[];if(head.includes('('))return null;let i=w+3;while(a[i]==='('&&a[i+1]===x){let d=0,j=i;do{if(a[j]==='(')d++;else if(a[j]===')')d--;j++}while(d&&j<a.length);const g=a.slice(i,j);if(d||g.slice(-4).join(' ')!=='-write info: +delete )'||g.filter(t=>/^mpr:/.test(t)).length!==1||g.filter(t=>t==='-write').length!==1)break;parts.push([...head,...g,'null:']);i=j}
  const rest=a.slice(i);if(parts.length<2||!rest.length||rest.some(t=>/^mpr:/.test(t)&&t!==x))return null;return[...parts,[...head,...rest]]}
/** Same as loadMagick, but spreads independent parts over the CPU cores. Returns run(args, files) -> Promise. */
export async function poolMagick(url,bytes,n=4){const mod=await WebAssembly.compile(bytes),ws=Array.from({length:n},()=>{const w=new Worker(url,{type:'module'});w.q=new Map();w.onmessage=({data:d})=>{const f=w.q.get(d.k);w.q.delete(d.k);d.x?f[1](Error(d.x)):f[0](d)};w.onerror=e=>{for(const f of w.q.values())f[1](Error(e.message||'helper stopped'));w.q.clear()};w.postMessage({mod});return w});let k=0
  const one=(a,files)=>new Promise((ok,no)=>{const w=ws.reduce((m,x)=>x.q.size<m.q.size?x:m);w.q.set(++k,[ok,no]);w.postMessage({k,a,files:[...files].filter(([p])=>a.includes(p))})})
  const run=async(args,files)=>{const p=split(args);const r=await Promise.all((p||[args]).map(a=>one(a,files)));const bad=r.find(x=>x.code);return{code:bad?bad.code:0,stdout:r.map(x=>x.stdout).join(''),stderr:r.map(x=>x.stderr).filter(Boolean).join('\n'),read:f=>{for(const x of r)if(x.made.has(f))return x.made.get(f);throw Error('no '+f)}}}
  return run}

/** A made-up analysis of a made-up picture. Browsers run new WebAssembly slowly at first; doing this once in the background means the first real photo is fast. */
export function warmup(profiles){const m=['(','-clone','0','-channel','R','-normalize','-channel','G','-normalize','-channel','B','-normalize','+channel','-negate',')','(','-clone','1','-colorspace','HSB','-channel','red','-separate','+channel','-black-threshold','10%','-white-threshold','90%','-fill','black','-opaque','white','-threshold','0',')','(','-clone','1','-colorspace','HSL','-channel','blue','-negate','-separate','+channel','-threshold','60%',')','(','-clone','2-3','-compose','Multiply','-composite',')','-delete','0,2,3','-compose','CopyOpacity','-composite','-scale','1x1!','-alpha','off','-colorspace','HSB','-depth','8','-format','%[pixel:u]\\n','-write','info:','+delete',')']
  const g=['(','mpr:w','-profile',profiles[0],...m];return['-quiet','/warm.tif','-gravity','Center','-crop','90x90%+0+0','+repage','-blur','0x2','-write','mpr:w','+delete',...g,...g,...g,'mpr:w','-intent','Absolute','-profile',profiles[1],'-strip','-depth','8','-write','/warm.ppm','null:']}
