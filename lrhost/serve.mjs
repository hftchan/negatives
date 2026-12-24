#!/usr/bin/env node
// node serve.mjs config.json : serves the page and YOUR copy of the plug-in to your own devices. Binds to one address only.
import http from'node:http';import fs from'node:fs';import path from'node:path';import zlib from'node:zlib';import{randomUUID,createHash}from'node:crypto';import{pack}from'./pack.mjs'
const cfg=JSON.parse(fs.readFileSync(process.argv[2]||'config.json')),web=new URL('./web/',import.meta.url).pathname,TY={html:'text/html; charset=utf-8',js:'text/javascript',mjs:'text/javascript',wasm:'application/wasm',lua:'text/plain',json:'application/json',png:'image/png'}
if(!cfg.host||cfg.host==='0.0.0.0')throw Error('Set "host" to a private address (127.0.0.1 or this machine\'s Tailscale address)')
const mid=cfg.state+'.machine';if(!fs.existsSync(mid))fs.writeFileSync(mid,randomUUID());const machine=fs.readFileSync(mid,'utf8')
const body=(q,max)=>new Promise((ok,no)=>{const b=[];let n=0;q.on('data',d=>{n+=d.length;if(n>max){no(Error('too big'));q.destroy()}b.push(d)});q.on('end',()=>ok(Buffer.concat(b)));q.on('error',no)})
const tree=(d,r='')=>!d||!fs.existsSync(d)?[]:fs.readdirSync(d,{withFileTypes:true}).flatMap(e=>e.isDirectory()?tree(path.join(d,e.name),r+e.name+'/'):[r+e.name])
// what the plug-in saves for itself (presets, roll list, licence backup) lives next to its settings
const own=cfg.state+'.files',PS='Library/Application Support/Negative Lab Pro/Presets/'
function bundle(){const l=[],b=[],put=(n,f)=>{const x=fs.readFileSync(f);l.push([n,x.length]);b.push(x)};for(const f of tree(cfg.presets))put('/state/'+PS+f,path.join(cfg.presets,f));for(const f of tree(own))put('/state/'+f,path.join(own,f));for(const d of['','profiles','img'])for(const f of fs.readdirSync(path.join(cfg.plugin,d))){const p=path.join(cfg.plugin,d,f);if(!fs.statSync(p).isFile())continue;const x=fs.readFileSync(p);l.push([path.posix.join('/plugin',d,f),x.length]);b.push(x)}const h=Buffer.from(JSON.stringify(l)),n=Buffer.alloc(4);n.writeUInt32LE(h.length);return Buffer.concat([n,h,...b])}
const un=s=>s.replace(/&quot;/g,'"').replace(/&apos;/g,"'").replace(/&lt;/g,'<').replace(/&gt;/g,'>').replace(/&amp;/g,'&'),attrs=x=>Object.fromEntries([...x.matchAll(/crs:(\w+)="([^"]*)"/g)].map(m=>[m[1],un(m[2])])),alt=(x,k)=>un(new RegExp(`<crs:${k}>[\\s\\S]*?x-default">([^<]*)<`).exec(x)?.[1]||'')
const META=/^(PresetType|Cluster|UUID|Supports\w+|Requires\w+|CameraModelRestriction|Copyright|ContactInfo|Version|HasSettings|CameraProfileDigest|Table_\w+)$/,val=v=>/^(true|false)$/i.test(v)?/^t/i.test(v):v!==''&&isFinite(v)?+v:v
let nl=0;const keys=[],looks=new Map(),presets=[];for(const f of tree(cfg.looks))if(/\.xmp$/i.test(f)){const p=path.join(cfg.looks,f),x=fs.readFileSync(p,'utf8'),k=/<crs:Look>([\s\S]*)<\/crs:Look>/.exec(x),top=k?x.replace(k[0],''):x,a=attrs(top);if(a.PresetType==='Look'){for(const k of[a.UUID,a.RGBTable,alt(top,'Name')])if(k)looks.set(k,p);nl++;if(a.RGBTable)keys.push(a.RGBTable);continue}
  const s=Object.fromEntries(Object.entries(a).filter(([k])=>!META.test(k)).map(([k,v])=>[k,val(v)]));if(k){const l=attrs(k[1]);s.Look={Name:l.Name||'',...(l.Name?{Amount:+(l.Amount??1),UUID:l.UUID,Group:alt(k[1],'Group'),SupportsMonochrome:val(l.SupportsMonochrome||'false'),SupportsOutputReferred:val(l.SupportsOutputReferred||'false')}:{})}}
  presets.push({name:alt(top,'Name'),uuid:a.UUID,group:alt(top,'Group'),settings:s})}
const PJ=JSON.stringify(presets),LK=JSON.stringify(keys);console.log(presets.length,'presets,',nl,'film looks')
/** a public host name: no addresses, no names of this network */
const PUB=/^(?!.*\.(local|internal|lan|home|arpa|ts\.net)$)([a-z0-9-]+\.)+[a-z]{2,}$/
const norm=s=>s.toLowerCase().replace(/[^a-z0-9+]/g,'')
// Deduplicated universal pack of ALL camera profiles (.dcp): shared large tags (HSV LUT + ToneCurve) stored once -> 1.1 GB becomes ~500 KB!
let dcpPackBuf=null
function buildDcpPack(){if(dcpPackBuf)return dcpPackBuf;const files=cfg.dcp&&fs.existsSync(cfg.dcp)?fs.readdirSync(cfg.dcp).filter(f=>/\.dcp$/i.test(f)).sort():[]
  const SZ=[0,1,1,2,4,8,1,1,2,4,8,4,8],blobMap=new Map(),blobs=[],cams={}
  for(const f of files){const d=fs.readFileSync(path.join(cfg.dcp,f));if(d.length<12)continue;const n=d.readUInt16LE(8);if(d.length<10+12*n)continue
    const tags=[];for(let i=0;i<n;i++){const o=10+12*i,t=d.readUInt16LE(o),y=d.readUInt16LE(o+2),c=d.readUInt32LE(o+4);if(y>=13)continue
      const z=SZ[y]*c,p=z>4?d.readUInt32LE(o+8):o+8;if(p+z>d.length)continue;const b=d.subarray(p,p+z)
      if(z>128){const h=createHash('sha256').update(b).digest('hex');let idx=blobMap.get(h);if(idx===undefined){idx=blobs.length;blobMap.set(h,idx);blobs.push(Buffer.from(b))}tags.push([t,y,c,idx])}
      else tags.push([t,y,c,b.toString('base64')])}
    const m=/^Negative Lab - (.+) v2\.3\.dcp$/i.exec(f);cams[norm(m?m[1]:f)]=tags}
  const meta=Buffer.from(JSON.stringify({blobs:blobs.map(b=>b.length),cams})),hdr=Buffer.alloc(4);hdr.writeUInt32LE(meta.length)
  dcpPackBuf=zlib.deflateSync(Buffer.concat([hdr,meta,...blobs]),{level:6})
  console.log(`dcp-pack: ${Object.keys(cams).length} cameras, ${blobs.length} shared blobs, ${(dcpPackBuf.length/1024).toFixed(0)} KB compressed`)
  return dcpPackBuf}
http.createServer(async(q,s)=>{const send=(c,b,t='text/plain')=>{s.writeHead(c,{'content-type':t,'content-length':Buffer.byteLength(b),'cache-control':'no-cache'});s.end(b)}
  try{const u=URL.parse(q.url.replace(/^\/+/,'/'),'http://x');if(!u)return send(400,'bad address')
    if(q.method==='POST'&&q.headers.origin&&new URL(q.headers.origin).host!==q.headers.host)return send(403,'other site')
    if(u.pathname==='/bundle')return send(200,bundle(),'application/octet-stream')
    if(u.pathname==='/dcp-pack')return send(200,buildDcpPack(),'application/octet-stream')
    if(u.pathname==='/state'){if(q.method==='POST'){const b=await body(q,4e6),t=cfg.state+'.tmp';if(b[0]!==123)return send(400,'bad state');fs.writeFileSync(t,b);fs.renameSync(t,cfg.state);return send(200,'ok')}return send(200,JSON.stringify({machine,prefs:fs.existsSync(cfg.state)?fs.readFileSync(cfg.state,'utf8'):'{}'}),TY.json)}
    if(u.pathname==='/webpack'){const p=pack(web);return p.v===u.searchParams.get('have')?send(204,''):send(200,p.data,'application/octet-stream')}
    if(u.pathname==='/presets')return send(200,PJ,TY.json)
    if(u.pathname==='/look'){const f=looks.get(u.searchParams.get('id'));return f?send(200,fs.readFileSync(f),'text/xml'):send(404,'no look')}
    if(u.pathname==='/own'&&q.method==='POST'){const n=u.searchParams.get('path')||'',f=path.join(own,n);if(!/^(Library|home)\//.test(n)||n.includes('\0')||n.split('/').some(x=>!x||x==='.'||x==='..')||tree(own).length>2000)return send(400,'bad path');if(u.searchParams.has('gone')){fs.rmSync(f,{force:true});return send(200,'ok')}const b=await body(q,8e6);fs.mkdirSync(path.dirname(f),{recursive:true});fs.writeFileSync(f+'.tmp~',b);fs.renameSync(f+'.tmp~',f);return send(200,'ok')}
    if(u.pathname==='/dcp'){const w=norm('Negative Lab - '+u.searchParams.get('name')+' v2.3.dcp'),f=fs.readdirSync(cfg.dcp).find(f=>norm(f)===w);return f?send(200,fs.readFileSync(path.join(cfg.dcp,f)),'application/octet-stream'):send(404,'no profile')}
    if(u.pathname==='/relay'&&q.method==='POST'){const r=JSON.parse(await body(q,1e6)),h=new URL(r.url);if(h.protocol!=='https:'||!(cfg.relay||[]).includes(h.hostname)){console.log('plug-in asked for',h.hostname,'- not in "relay"');return send(200,JSON.stringify({error:'not allowed: '+h.hostname,ask:PUB.test(h.hostname)&&h.protocol==='https:'?h.hostname:undefined}),TY.json)}
      const x=await fetch(h,{method:r.method.toUpperCase(),body:r.method==='post'?r.body||'':undefined,headers:Object.fromEntries((r.headers||[]).filter(x=>x.field).map(x=>[x.field,x.value])),redirect:'error',signal:AbortSignal.timeout(20000)});return send(200,JSON.stringify({status:x.status,body:await x.text()}),TY.json)}
    if(u.pathname==='/allow'&&q.method==='POST'){const h=u.searchParams.get('host')||'',f=process.argv[2]||'config.json';if(!PUB.test(h))return send(400,'not a public host');if(!(cfg.relay||=[]).includes(h)){cfg.relay.push(h);const c=JSON.parse(fs.readFileSync(f));c.relay=cfg.relay;fs.writeFileSync(f,JSON.stringify(c,null,1)+'\n')}console.log('allowed',h);return send(200,'ok')}
    if(u.pathname==='/looks')return send(200,LK,TY.json)
    if(u.pathname==='/log'&&q.method==='POST'){console.log('phone:',(await body(q,1e5)).toString().slice(0,4000));return send(200,'ok')}
    /* results of the self-test app: reports/<run>/<name> next to the settings */
    if(u.pathname==='/report'&&q.method==='POST'){const r=u.searchParams.get('run')||'',n=u.searchParams.get('name')||'',d=path.join(path.dirname(cfg.state),'reports',r);if(!/^[\w-]{1,40}$/.test(r)||!/^\w[\w.-]{0,60}$/.test(n))return send(400,'bad name');const b=await body(q,12e6);fs.mkdirSync(d,{recursive:true});if(fs.readdirSync(d).length>200||fs.readdirSync(path.dirname(d)).length>200)return send(400,'too many reports');fs.writeFileSync(path.join(d,n),b);return send(200,'ok')}
    const m=/^\/files\/([\w.-]+)$/.exec(u.pathname);if(m&&cfg.files&&!m[1].startsWith('.')){const f=path.join(cfg.files,m[1]);if(!fs.existsSync(f))return send(404,'not found');s.writeHead(200,{'content-type':'application/octet-stream','content-length':fs.statSync(f).size,'content-disposition':`attachment; filename="${m[1]}"`});return fs.createReadStream(f).pipe(s)}
    const f=path.join(web,u.pathname==='/'?'index.html':path.normalize(decodeURIComponent(u.pathname)));if(!f.startsWith(web)||!fs.existsSync(f)||!fs.statSync(f).isFile())return send(404,'not found');send(200,fs.readFileSync(f),TY[f.split('.').pop()]||'application/octet-stream')
  }catch(e){console.log(q.url,e);if(!s.headersSent)send(500,'error')}
}).listen(cfg.port||8790,cfg.host,()=>console.log(`http://${cfg.host}:${cfg.port||8790}`))
