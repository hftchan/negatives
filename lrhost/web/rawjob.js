// Everything that touches the raw file itself: read it, average it down, compress its sensor data. R: the LibRaw module instance.
/** Camera make and model exactly as written in the file (Lightroom shows these; LibRaw tidies them). */
export function exifCamera(b){const v=new DataView(b.buffer,b.byteOffset,b.length),s=(o,n)=>String.fromCharCode(...b.subarray(o,o+n));let o=0;if(s(0,8)==='FUJIFILM'){const j=v.getUint32(84);for(let k=j;k<j+65536;k++)if(b[k]===69&&s(k,6)==='Exif\0\0'){o=k+6;break}}else if(s(4,4)==='ftyp'){for(let k=0;k<65536;k++)if(b[k]===67&&s(k,4)==='CMT1'){o=k+4;break}}
  try{const le=s(o,2)==='II',d=o+v.getUint32(o+4,le),n=v.getUint16(d,le),r={};for(let i=0;i<n&&i<200;i++){const e=d+2+12*i,t=v.getUint16(e,le);if(t===271||t===272||t===50708){const c=v.getUint32(e+4,le),p=c>4?o+v.getUint32(e+8,le):e+8;r[t]=s(p,c).replace(/\0.*$/s,'').trim()}}return r[271]&&r[272]?{make:r[271],model:r[272],unique:r[50708]}:null}catch{return null}}
import{bytes}from'./net.js'
export function rawJobs(R){
/** open a raw file, use it, close it */
async function withRaw(file,f){const n=file.size??file.length,p=R._malloc(n);if(!p)throw Error('Not enough memory for this photo')
  if(file.url)for(let at=0;at<n;at+=8<<20){const b=await bytes(file.url,{headers:{range:`bytes=${at}-${Math.min(n,at+(8<<20))-1}`}});if(b.length!==Math.min(n-at,8<<20))throw Error('The photo could not be read completely');R.HEAPU8.set(b,p+at)}
  else if(file.slice&&file.arrayBuffer)for(let at=0;at<n;at+=8<<20)R.HEAPU8.set(new Uint8Array(await file.slice(at,at+(8<<20)).arrayBuffer()),p+at);else R.HEAPU8.set(file,p)   // straight into LibRaw's memory, never whole in ours
  const i=JSON.parse(R.ccall('raw_open','string',['number','number'],[p,n])),ex=i.error?null:exifCamera(R.HEAPU8.subarray(p,p+n));R._free(p);if(i.error)throw Error(i.error);const[cl,ct,cw,ch]=i.inset;i.crop=cl>=0&&ct>=0&&cw>0&&ch>0&&cl+cw<=i.width&&ct+ch<=i.height?i.inset:[0,0,i.width,i.height];try{return f(i,ex)}finally{R.ccall('raw_close',null,[],[])}}
const sensor=i=>{const q=R.ccall('raw_data','number')/2;return R.HEAPU16.subarray(q,q+i.pitch*(i.height+i.top))}
/** sensor data, losslessly compressed: about half the size. Done one row of tiles at a time, so only one row is ever held twice */
function packed(i,tw=512,th=512){const n=Math.ceil(i.width/tw),cap=(i.width+tw)*th*2+65536,c=R._malloc(4*n),o=R._malloc(cap),tiles=[],parts=[];if(!o||!c)return null
  for(let y=0;y<i.height;y+=th){const p=R.ccall('raw_data','number')+2*((i.top+y)*i.pitch+i.left),z=R.ccall('lj_image','number',Array(9).fill('number'),[p,i.pitch,i.width,Math.min(th,i.height-y),tw,th,o,cap,c]);if(z<=0)return null;tiles.push(...R.HEAPU32.subarray(c>>2,(c>>2)+n));parts.push(R.HEAPU8.slice(o,o+z))}
  R._free(o);R._free(c);return{tw,th,tiles,parts,size:tiles.reduce((a,b)=>a+b,0)}}
/** picture averaged down to at most `max` pixels on the long side: half-float RGBA */
function shrink(i,max){const o=R._malloc(8),q=R.ccall('raw_shrink','number',Array(7).fill('number'),[...i.crop,max,o,o+4]);if(!q)throw Error('Not enough memory for this photo');const w=R.HEAP32[o>>2],h=R.HEAP32[(o>>2)+1],a=R.HEAPU16.slice(q/2,q/2+w*h*4);R._free(q);R._free(o);return{w,h,a}}
return{open:(b,big,small,thumb)=>withRaw(b,(i,ex)=>({ex,i,big:big?shrink(i,big):null,small:shrink(i,small),thumb:thumb?shrink(i,thumb):null})),pixels:(b,max)=>withRaw(b,i=>shrink(i,max)),pack:b=>withRaw(b,i=>packed(i)||sensor(i).slice())}}
/** Runs jobs on `lanes` cores, reusing each WASM worker up to 8 jobs before recycling memory. Urgent jobs (the photo on screen) go first. */
export function rawPool(url,mod,lanes=2){const make=()=>{const w=new Worker(url,{type:'module'});w.jobs=0;w.onerror=e=>{w.bad=e.message||'A helper could not start'};w.postMessage({mod});return w};const spare=Array.from({length:lanes},make),queue=[]
  const next=()=>{while(spare.length&&queue.length){const j=queue.shift();one(...j.a).then(j.ok,j.no)}}
  const one=(op,file,a)=>new Promise((ok,no)=>{let w=spare.pop();if(w.bad){w.terminate();w=make()}const end=(f,x,recycle)=>{if(recycle||++w.jobs>=8){w.terminate();spare.push(make())}else{w.onmessage=null;w.onerror=e=>{w.bad=e.message||'A helper could not start'};spare.push(w)}f(x);next()};w.onmessage=({data:d})=>d.x?end(no,Error(d.x),true):end(ok,d.r,false);w.onerror=e=>end(no,Error(e.message||'Not enough memory for this photo'),true);w.postMessage({op,file:file.url?{...file,url:new URL(file.url,location.href).href}:file,a})})
  return(op,file,...a)=>new Promise((ok,no)=>{const j={a:[op,file,a],ok,no};op==='pixels'?queue.unshift(j):queue.push(j);next()})}
