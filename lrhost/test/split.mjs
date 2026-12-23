// node test/split.mjs <args.json> <profiles-dir> <in.tif>... : the split analysis gives exactly the same answers as the one long command
import fs from'node:fs';import im from'../web/im.mjs';import{loadMagick,split}from'../web/magick.js'
const[,,aj,prof,...tifs]=process.argv,run=await loadMagick(im,fs.readFileSync(new URL('../web/im.wasm',import.meta.url))),a=JSON.parse(fs.readFileSync(aj)),inp=a.find(x=>x.endsWith('.tif')),ppm=a.find(x=>x.endsWith('.ppm'));let bad=0
const go=async(a,f)=>{while(!run.ready())await new Promise(r=>setTimeout(r,2));return run([...a],f)}
for(const t of tifs){const f=new Map([[inp,fs.readFileSync(t)]]);for(const n of['ProPhoto','MelissaRGB'])f.set('/plugin/profiles/'+n+'.icc',fs.readFileSync(prof+'/'+n+'.icc'));const w=await go(a,f),W=Buffer.from(w.read(ppm)),p=split(a);let s='',P;for(const x of p){const r=await go(x,f);s+=r.stdout;if(x.includes(ppm))P=Buffer.from(r.read(ppm))}const ok=s===w.stdout&&P.equals(W);if(!ok)bad++;console.log(ok?'pass':'FAIL',t.split('/').pop(),p.length+' parts',JSON.stringify(s),P.length+' bytes')}
process.exit(bad?1:0)
