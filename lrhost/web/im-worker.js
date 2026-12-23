// One ImageMagick helper on its own CPU core.
import im from'./im.mjs';import{loadMagick}from'./magick.js'
let run;onmessage=async({data:d})=>{if(d.mod){run=loadMagick(im,d.mod);return}try{const r=await run;while(!r.ready())await new Promise(f=>setTimeout(f,2));const o=r([...d.a],d.files),made=new Map();d.a.forEach((a,i)=>{if(a[0]==='/'&&(d.a[i-1]==='-write'||i===d.a.length-1))try{made.set(a,o.read(a))}catch{}});postMessage({k:d.k,code:o.code,stdout:o.stdout,stderr:o.stderr,made})}catch(x){postMessage({k:d.k,x:String(x?.message||x)})}}
