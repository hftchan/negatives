// node test/magick.mjs <in.tif> <profiles-dir> <b.log> <outdir> : the plug-in's own analysis command in WebAssembly
import fs from'node:fs';import im from'../web/im.mjs';import{loadMagick,parseCommand}from'../web/magick.js'
const[,,tif,prof,log,out]=process.argv,run=await loadMagick(im,fs.readFileSync(new URL('../web/im.wasm',import.meta.url)))
const c=fs.readFileSync(log,'utf8').split('\n').find(l=>l.startsWith('EXEC ')).slice(5),p=parseCommand(c),inp=p.args.find(a=>a.endsWith('.tif')),ppm=p.args.find(a=>a.endsWith('.ppm')),f=new Map([[inp,fs.readFileSync(tif)]])
for(const n of['ProPhoto','MelissaRGB'])f.set('/plugin/profiles/'+n+'.icc',fs.readFileSync(prof+'/'+n+'.icc'))
fs.writeFileSync(out+'/args.json',JSON.stringify(p.args.slice(1)));const t=Date.now(),r=run(p.args.slice(1),f);console.log('wasm',Date.now()-t,'ms code',r.code,'\nstdout:\n'+r.stdout+'stderr:',r.stderr.slice(0,600));fs.writeFileSync(out+'/wasm.ppm',r.read(ppm))
