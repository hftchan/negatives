// node test/vs-adobe.mjs <raw> <dcp> <sdk-render.ppm of the uncropped picture> : my renderer (no edits) against Adobe's DNG SDK
import fs from'node:fs';import raw0 from'../web/raw.mjs';import*as C from'../web/camraw.js';import*as D from'../web/dng.js'
const[,,rf,df,pf]=process.argv,R=await raw0(),b=fs.readFileSync(rf),p=R._malloc(b.length);R.HEAPU8.set(b,p);const i=JSON.parse(R.ccall('raw_open','string',['number','number'],[p,b.length]));if(i.error)throw i.error;i.crop=i.inset
const f=fs.readFileSync(pf),m=/^P6\s+(\d+)\s+(\d+)\s+255\s/.exec(f.subarray(0,40).toString('latin1')),w=+m[1],h=+m[2],a=f.subarray(m[0].length),n=D.neutralFromWB(i.wb),prof=C.parseDCP(fs.readFileSync(df))
const o=R._malloc(8),q=R.ccall('raw_shrink','number',Array(7).fill('number'),[...i.crop,1e5,o,o+4]),W=R.HEAP32[o>>2],H=R.HEAP32[(o>>2)+1],big={w:W,h:H,a:R.HEAPU16.subarray(q/2,q/2+W*H*4)}
const im=C.toSpace(C.render(C.cut(big,{},[w,h]),prof,n,{WhiteBalance:'As Shot'}),'sRGB');if(im.w!==w||im.h!==h)throw`size ${im.w}x${im.h}, expected ${w}x${h}`
const s=[0,0,0],e=[0,0,0],all=[];for(let k=0;k<w*h*3;k++){const d=im.a[k]-a[k];s[k%3]+=d;e[k%3]+=Math.abs(d);all.push(Math.abs(d))}
all.sort((x,y)=>x-y);console.log('size',w,h,'mean signed diff RGB',s.map(v=>(v/w/h).toFixed(2)).join(' '),'| mean abs',e.map(v=>(v/w/h).toFixed(2)).join(' '),'| median',all[all.length>>1],'95%',all[all.length*.95|0],'max',all.at(-1));process.exit(Math.max(...e)/w/h>2?1:0)
