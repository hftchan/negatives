// Handle one job at a time. The pool retires the worker on failure or after eight jobs.
import raw from'./raw.mjs';import{rawJobs}from'./rawjob.js'
let J;onmessage=async({data:d})=>{if(d.mod){J=raw({instantiateWasm:(info,done)=>{WebAssembly.instantiate(d.mod,info).then(i=>done(i,d.mod));return{}}}).then(rawJobs);return}
  try{const r=await(await J)[d.op](d.file,...d.a);postMessage({r},r.small?[r.big,r.small,r.thumb].filter(Boolean).map(m=>m.a.buffer):r.parts?r.parts.map(p=>p.buffer):[(r.a||r).buffer])}catch(x){postMessage({x:String(x?.message||x)})}}
