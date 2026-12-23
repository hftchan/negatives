// node test/webkit.cjs <url> <raw> <outdir> : the whole phone page in WebKit (Safari's engine), iPhone 15 Pro sized. PLAYWRIGHT and WEBKIT env point at an install.
const fs=require('fs'),{webkit}=require(process.env.PLAYWRIGHT);const[,,url,raw,out]=process.argv
;(async()=>{const t0=Date.now(),T=(...a)=>console.log(((Date.now()-t0)/1000).toFixed(1)+'s',...a)
const b=await webkit.launch({executablePath:process.env.WEBKIT}),c=await b.newContext({viewport:{width:393,height:745},deviceScaleFactor:3,hasTouch:true,acceptDownloads:true}),p=await c.newPage()
p.on('console',m=>T('console',m.text().slice(0,300)));p.on('pageerror',e=>T('PAGEERROR',e.message))
const area=()=>p.evaluate(()=>{const s=document.getElementById('stage').getBoundingClientRect(),a=app.place();return{x:s.x+a.x,y:s.y+a.y,width:a.w,height:a.h}}),shot=n=>p.screenshot({path:`${out}/${n}.png`}),state=async()=>({hint:await p.textContent('#hint'),toast:await p.evaluate(()=>{const e=document.getElementById('toast');return e.style.display==='block'?e.textContent:''})})
try{
await p.goto(url);await p.waitForFunction(()=>!document.getElementById('open').disabled,null,{timeout:9000});T('page ready')
await p.setInputFiles('#file',raw);await p.waitForFunction(()=>window.app&&app.photos.length&&app.frames()>0,null,{timeout:9000});T('raw shown',await state());await shot('1-open')
await p.click('#bcrop');await p.waitForTimeout(600);const cv=await area(),want=[.182,.092,.762,.96]
for(const[n,x,y]of[[0,want[0],want[1]],[3,want[2],want[3]]]){const h=await p.locator('#crop i').nth(n).boundingBox();await p.mouse.move(h.x+22,h.y+22);await p.mouse.down();await p.mouse.move(cv.x+x*cv.width,cv.y+y*cv.height,{steps:6});await p.mouse.up()}
await p.waitForTimeout(300);await shot('2-crop');T('crop',await p.evaluate(()=>{const s=app.photos[0].s;return[s.CropLeft,s.CropTop,s.CropRight,s.CropBottom].map(v=>+v.toFixed(3))}));await p.click('#bcrop')
await p.click('#bwb');await p.waitForTimeout(700);const c2=await area(),[wx,wy]=(process.env.WB||'.171,.5').split(',').map(Number);await p.mouse.click(c2.x+wx*c2.width,c2.y+wy*c2.height);await p.waitForTimeout(700);T('film border',await state());await shot('3-border')
await p.click('#bnlp');const t2=Date.now();await p.waitForSelector('#win.show',{timeout:9000});await p.waitForTimeout(700);await shot('4-plugin');T('plug-in window opened in',Date.now()-t2-700,'ms; buttons:',await p.locator('#foot button').allTextContents())
const t1=Date.now();await p.getByRole('button',{name:/^convert/i}).last().click();await p.waitForFunction(()=>(app.photos[0].s.MaskGroupBasedCorrections||[]).length>0||JSON.stringify(app.photos[0].s.ToneCurvePV2012Red||[]).length>14,null,{timeout:12000});T('converted in',Date.now()-t1,'ms',await p.evaluate(()=>JSON.stringify([app.photos[0].s.ToneCurvePV2012Red,app.photos[0].s.ToneCurvePV2012Green,app.photos[0].s.ToneCurvePV2012Blue])));await p.waitForTimeout(1500);await shot('5-converted')
T((await p.evaluate(()=>app.call('report'))).split('\n').filter(l=>/ ms$|^ops|LUT/i.test(l)&&!/^exec/.test(l)).slice(-30).join('\n'))
const ed=p.locator('#body .tabs button',{hasText:/^Edit$/}).first();if(await ed.count()){await ed.click();await p.waitForTimeout(500)}
const cur=()=>p.evaluate(()=>JSON.stringify(app.photos[0].s.MaskGroupBasedCorrections)),a=await cur(),sl=p.locator('#body input.slider:visible').first();T('sliders visible',await p.locator('#body input.slider:visible').count())
await sl.evaluate(e=>{e.value=+e.min+(e.max-e.min)*.7;e.dispatchEvent(new Event('input'))});await p.waitForTimeout(1500);T('first slider moved the picture:',a!==await cur());await shot('6-edit')
if(process.env.NOAPPLY){fs.writeFileSync(out+'/settings.json',await p.evaluate(()=>JSON.stringify(app.photos[0].s,null,1)));fs.writeFileSync(out+'/window.json',await p.evaluate(()=>JSON.stringify(Object.values(app.nodes()).map(o=>[o.n.kind,o.e.innerText?.slice(0,300),o.e.title]))));throw 'stopped before Apply: no trial conversion used'}
await p.locator('#foot button.main').click();await p.waitForFunction(()=>!document.getElementById('win').classList.contains('show'),null,{timeout:15000});await p.waitForTimeout(1200);await shot('7-applied')
for(const n of['Standard','With mask']){await p.click('#bsave');const d=p.waitForEvent('download',{timeout:9000});await p.getByRole('button',{name:n,exact:true}).click();const f=await d;await f.saveAs(`${out}/${f.suggestedFilename()}`);T('saved',f.suggestedFilename(),fs.statSync(`${out}/${f.suggestedFilename()}`).size)}
T('final',await state());fs.writeFileSync(out+'/settings.json',await p.evaluate(()=>JSON.stringify(app.photos[0].s,null,1)))
}catch(e){T('FAILED',String(e).slice(0,600),await state());await shot('fail')}
fs.writeFileSync(out+'/report.txt',await p.evaluate(()=>app.call('report')).catch(String));await b.close()})()
