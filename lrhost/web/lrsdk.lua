-- A stand-in for Lightroom Classic's plug-in SDK (Lua 5.1, no Adobe code). The plug-in runs unmodified on top.
local H={log={},unimpl={},tasks={},now=0,dialogs={}}
local cfg=...
H.cfg=cfg
local function note(kind,s) local k=kind..' '..s; if not H.log[k] then H.log[k]=0; H.log[#H.log+1]=k end H.log[k]=H.log[k]+1; if cfg.verbose then io.stderr:write('['..kind..'] '..s..'\n') end end
H.note=note
local esc={['"']='\\"',['\\']='\\\\',['\n']='\\n',['\r']='\\r',['\t']='\\t'}
function H.json(v) local t=type(v)
  if t=='string' then return '"'..v:gsub('[%c"\\]',function(c) return esc[c] or string.format('\\u%04x',c:byte()) end)..'"' end
  if t=='number' then return (v~=v or v==math.huge or v==-math.huge) and 'null' or string.format('%.14g',v) end
  if t~='table' then return t=='boolean' and tostring(v) or 'null' end
  local o={}; if #v>0 then for i=1,#v do o[i]=H.json(v[i]) end return '['..table.concat(o,',')..']' end
  for k,x in pairs(v) do local tx=type(x); if tx~='function' and tx~='userdata' then o[#o+1]=H.json(tostring(k))..':'..((k=='kids' or k=='items') and #x==0 and '[]' or H.json(x)) end end return '{'..table.concat(o,',')..'}'
end
-- SDK tables log each use and fail loudly when something is not implemented
local function api(name,t) return setmetatable({},{__index=function(_,k) note('sdk',name..'.'..tostring(k)); local v=t[k]; if v==nil then H.unimpl[name..'.'..tostring(k)]=true; note('MISSING',name..'.'..tostring(k)) end return v end}) end
local function class(name,methods,props) return {__index=function(o,k) if props and props[k] then note('sdk',name..'.'..k) return props[k](o) end local v=methods[k]; if v==nil then note('MISSING',name..':'..tostring(k)) else note('sdk',name..':'..k) end return v end} end

---- tasks: cooperative, as in Lightroom -------------------------------------------------
local LrTasks,LrFunctionContext={},{}
local function copcall(f,...)           -- pcall that tasks can yield through
  local co=coroutine.create(f); local a={n=select('#',...),...}
  while true do
    local r={coroutine.resume(co,unpack(a,1,a.n))}; r.n=#r
    if not r[1] then return false,type(r[2])=='string' and r[2]..(cfg.trace and '\n'..debug.traceback(co) or '') or r[2] end
    if coroutine.status(co)=='dead' then return unpack(r,1,table.maxn(r)) end
    a={coroutine.yield(unpack(r,2,table.maxn(r)))}; a.n=table.maxn(a)
  end
end
H.pcall=copcall
function LrTasks.startAsyncTask(f,name) H.tasks[#H.tasks+1]={co=coroutine.create(function() local ok,e=copcall(f); if not ok then note('TASK-ERROR',tostring(e)); js('error',tostring(e)) end end),wake=0,name=name} end
LrTasks.startAsyncTaskWithoutErrorHandler=LrTasks.startAsyncTask
function LrTasks.yield() if coroutine.running() then coroutine.yield(0) end end
function LrTasks.sleep(s) if coroutine.running() then coroutine.yield(s) end end
function LrTasks.canYield() return coroutine.running()~=nil end
LrTasks.pcall=copcall
function LrTasks.execute(cmd) note('exec',(cmd:gsub('%s+',' '))); return H.exec(cmd) end
-- one pass over every ready task; returns milliseconds until the next one is due, or -1 when idle
function H.step()
  H.now=tonumber(js('time')); local t0=H.now
  for i=#H.tasks,1,-1 do if coroutine.status(H.tasks[i].co)=='dead' then table.remove(H.tasks,i) end end
  for _,t in ipairs({unpack(H.tasks)}) do if t.wake<=H.now and coroutine.status(t.co)=='suspended' then local ok,w=coroutine.resume(t.co); if not ok then note('TASK-ERROR',tostring(w)) end; t.wake=tonumber(js('time'))+(tonumber(w) or 0) end end
  if H.prefsdirty then H.saveprefs() end
  local n=math.huge for _,t in ipairs(H.tasks) do if coroutine.status(t.co)~='dead' then n=math.min(n,t.wake) end end
  if H.afterstep then local now=tonumber(js('time')); local again=H.afterstep(n<=now,now); if again then n=math.min(n,again) end end
  return n==math.huge and -1 or math.max(0,math.ceil((n-tonumber(js('time')))*1000))
end
local Ctx=class('LrFunctionContext',{addCleanupHandler=function(s,f) table.insert(s.clean,1,f) end,addFailureHandler=function(s,f) table.insert(s.fail,1,f) end,addOperationTitleForError=function() end})
local function withctx(name,f,...)
  local c=setmetatable({clean={},fail={},name=name},Ctx); local r={copcall(f,c,...)}
  if not r[1] then for _,h in ipairs(c.fail) do h(false,r[2]) end end
  for _,h in ipairs(c.clean) do h(r[1],r[2]) end
  if not r[1] then error(r[2],0) end
  return unpack(r,2,table.maxn(r))
end
LrFunctionContext.callWithContext=withctx
function LrFunctionContext.pcallWithContext(n,f,...) return copcall(withctx,n,f,...) end
function LrFunctionContext.postAsyncTaskWithContext(n,f,...) local a={...}; LrTasks.startAsyncTask(function() withctx(n,f,unpack(a)) end,n) end
function LrFunctionContext.callWithEmptyEnvironment(f,...) return f(...) end

---- observable tables ---------------------------------------------------------------
local LrBinding={kUnsupportedDirection={}}
-- An observer runs at once. One that fails does not stop the others, and one that waits (it asks something, or lets other work go first) goes on as a task: Lua cannot pause inside an assignment
function H.observe(f,...) local co=coroutine.create(f); local ok,w=coroutine.resume(co,...); if not ok then note('OBSERVER',tostring(w)) elseif coroutine.status(co)~='dead' then H.tasks[#H.tasks+1]={co=co,wake=H.now+(tonumber(w) or 0),name='observer'} end end
local function observable(init,onset)
  local v,obs={},{}; for k,x in pairs(init or {}) do v[k]=x end
  local m={}
  function m.addObserver(self,k,a,b) if k==nil then note('NILOBS',debug.traceback('',2):gsub('%s+',' ')) return end local f=b or a; local who=b and a or nil; obs[k]=obs[k] or {}; table.insert(obs[k],{f=f,who=who}) end
  function m.removeObserver(self,k,who) for i=#(obs[k] or {}),1,-1 do if who==nil or obs[k][i].who==who then table.remove(obs[k],i) end end end
  function m.pairs() return pairs(v) end
  return setmetatable({},{__index=function(_,k) local x=v[k]; if x==nil then return m[k] end return x end,
    __newindex=function(t,k,x) if v[k]==x then return end v[k]=x; if onset then onset(v) end
      for _,o in ipairs({unpack(obs[k] or {})}) do if o.who then H.observe(o.f,o.who,t,k,x) else H.observe(o.f,t,k,x) end end end,
    __raw=v,__obs=obs})
end
H.observable=observable
function LrBinding.makePropertyTable(ctx) local t=observable(); H.lastProps=t; return t end
local function bindfn(kind) return function(...) return {__bind=true,kind=kind,args={...}} end end
for _,k in ipairs{'keyEquals','keyIsNot','keyIsNotNil','keyIsNil','negativeOfKey','andAllKeys','orAllKeys'} do LrBinding[k]=bindfn(k) end

---- files, paths, small utilities ----------------------------------------------------
local function sh(c) error("no shell here: "..c) end
local function q(s) return "'"..tostring(s):gsub("'","'\\''").."'" end
H.q=q; H.sh=sh
local SEP='/'
local LrPathUtils={}
function LrPathUtils.child(a,b) if not a then note('NILPATH','child(nil,'..tostring(b)..')'..debug.traceback('',2):gsub('%s+',' ')) a='' end return (a:gsub('/+$',''))..SEP..b end
function LrPathUtils.parent(p) return p:match('^(.+)[/\\][^/\\]+$') end
function LrPathUtils.leafName(p) return p:match('[^/\\]+$') end
function LrPathUtils.extension(p) return p:match('%.([^./\\]+)$') or '' end
function LrPathUtils.removeExtension(p) return (p:gsub('%.[^./\\]+$','')) end
function LrPathUtils.replaceExtension(p,e) return LrPathUtils.removeExtension(p)..'.'..e end
function LrPathUtils.addExtension(p,e) return p..'.'..e end
function LrPathUtils.standardizePath(p) return p end
function LrPathUtils.makeRelative(p,base) base=base:gsub('/+$','')..SEP; if p:sub(1,#base)==base then return p:sub(#base+1) end return p end
function LrPathUtils.makeAbsolute(p,base) if p:sub(1,1)=='/' then return p end return LrPathUtils.child(base,p) end
function LrPathUtils.isAbsolute(p) return p:sub(1,1)=='/' end
function LrPathUtils.isRelative(p) return p:sub(1,1)~='/' end
function LrPathUtils.getStandardFilePath(w) note('stdpath',tostring(w)); local d=cfg.home..(w=='appData' and '/Library/Application Support/Adobe/Lightroom' or '/user/files/'..w); js('mkdir',d); return d end
local LrFileUtils={}
function LrFileUtils.exists(p) if not p then return false end return js('exists',p) or false end
function LrFileUtils.chooseUniqueFileName(p) local n,i=p,1; while LrFileUtils.exists(n) do i=i+1; n=LrPathUtils.removeExtension(p)..'-'..i..(LrPathUtils.extension(p)~='' and '.'..LrPathUtils.extension(p) or '') end return n end
function LrFileUtils.fileAttributes(p) local s=js('stat',p); if not s then return {} end local z,t=s:match('(%d+) (%d+)'); return {fileSize=tonumber(z),fileModificationDate=tonumber(t)-978307200,fileCreationDate=tonumber(t)-978307200} end
function LrFileUtils.readFile(p) local f=io.open(p,'rb'); if not f then return nil end local s=f:read('*a'); f:close(); return s end
function LrFileUtils.delete(p) return os.remove(p) and true or false end
LrFileUtils.moveToTrash=LrFileUtils.delete
function LrFileUtils.copy(a,b) return js('copy',a,b)=='1' end
function LrFileUtils.move(a,b) return os.rename(a,b) and true or false end
function LrFileUtils.createDirectory(p) return js('mkdir',p)=='1' end
LrFileUtils.createAllDirectories=LrFileUtils.createDirectory
function LrFileUtils.isDeletable(p) return LrFileUtils.exists(p)~=false end
function LrFileUtils.makeFileWritable(p) return true end
function LrFileUtils.resolveAllAliases(p) return p end
function LrFileUtils.pathsLocateSameFile(a,b) return a==b end
function LrFileUtils.isEmptyDirectory(p) return js('list',p,'all')=='' end
function LrFileUtils.volumeAttributes() return {fileSystemFreeSize=4e9,fileSystemSize=8e9} end
function LrFileUtils.isReadable(p) return LrFileUtils.exists(p)~=false end
LrFileUtils.isWritable=LrFileUtils.isReadable
local function lister(kind) return function(p) local t={} for l in (js('list',p,kind) or ''):gmatch('[^\n]+') do t[#t+1]=l end local i=0 return function() i=i+1 return t[i] end end end
LrFileUtils.files=lister('files'); LrFileUtils.recursiveFiles=lister('tree'); LrFileUtils.directoryEntries=lister('all')
local LrUUID={}; math.randomseed(os.time())
function LrUUID.generateUUID() return js('uuid') end
local LrDate={currentTime=function() return tonumber(js('time'))-978307200 end}
function LrDate.timeToUserFormat(t,f) return os.date(f or '%Y-%m-%d %H:%M:%S',t+978307200) end
function LrDate.timeToPosixDate(t) return t+978307200 end
function LrDate.timeToW3CDate(t) return os.date('!%Y-%m-%dT%H:%M:%SZ',t+978307200) end
function LrDate.timestampToComponents(t) local d=os.date('*t',t+978307200) return d.year,d.month,d.day,d.hour,d.min,d.sec end
local LrStringUtils={trimWhitespace=function(s) return (s:gsub('^%s+',''):gsub('%s+$','')) end,lower=string.lower,upper=string.upper,encodeBase64=function(s) return js('base64',s) end,compareStrings=function(a,b) return a<b end,numberToString=function(n,p) return string.format('%.'..(p or 0)..'f',n) end}
local Col={red=function(s) return s.r end,green=function(s) return s.g end,blue=function(s) return s.b end,alpha=function(s) return s.a end,type=function() return 'LrColor' end}
local LrColor=setmetatable({},{__call=function(_,r,g,b,a) if type(r)=='string' then return setmetatable({name=r,r=0,g=0,b=0,a=1},{__index=Col}) end if not g then return setmetatable({r=r or 0,g=r or 0,b=r or 0,a=1},{__index=Col}) end return setmetatable({r=r,g=g,b=b,a=a or 1},{__index=Col}) end})
local LrErrors={throwUserError=function(m) error(m,0) end,throwCanceled=function() error('canceled',0) end,isCanceledError=function(e) return e=='canceled' end}
local LrLogger=function(name) local o={}; for _,l in ipairs{'trace','debug','info','warn','error','fatal','tracef','debugf','infof','warnf','errorf'} do o[l]=function(_,...) if cfg.pluginlog then local t={} for i=1,select('#',...) do t[i]=tostring((select(i,...))) end io.stderr:write('  <plugin '..l..'> '..table.concat(t,' ')..'\n') end end end
  o.enable=function() end; o.disable=function() end; o.quick=function(s,...) local r={} for i,l in ipairs{...} do r[i]=function(...) return o[l](o,...) end end return unpack(r) end; return o end
local LrSystemInfo={osVersion=function() return cfg.win and 'Windows 11' or 'macOS 15.0' end,architecture=function() return 'x64' end,memSize=function() return 8*2^30 end,numCPUs=function() return 6 end,summaryString=function() return 'host' end,appWindowSize=function() return 1440,900 end,displayInfo=function() return {{width=1440,height=900,hasAppMain=true}} end,is64Bit=function() return true end}

---- preferences: saved to disk, so the plug-in's own trial and licence records persist ---------
local function ser(v) local t=type(v) if t=='table' then local o={} local mt=getmetatable(v); for k,x in pairs(mt and mt.__raw or v) do if type(x)~='function' and type(k)~='table' then o[#o+1]='['..ser(k)..']='..ser(x) end end table.sort(o) --[[ the same table always gives the same text ]] return '{'..table.concat(o,',')..'}' elseif t=='string' then return string.format('%q',v) elseif t=='number' then return v~=v and '0/0' or v==math.huge and '1/0' or v==-math.huge and '-1/0' or string.format('%.17g',v) else return tostring(v) end end
H.ser=ser
local function loadt(p) local f=loadfile(p); if not f then return {} end return f() or {} end
H.loadt=loadt

local prefs=observable(assert(loadstring('return '..(cfg.prefs or '{}')))(),function() H.prefsdirty=true end)
function H.saveprefs() js('prefs',ser(getmetatable(prefs).__raw)); H.prefsdirty=false end
H.prefs=prefs
local LrPrefs={prefsForPlugin=function() return prefs end}

---- user interface: recorded as a tree --------------------------------------------------
local LrView={}
local VF={}
local kinds={'row','column','view','static_text','edit_field','password_field','push_button','checkbox','radio_button','popup_menu','combo_box','slider','color_well','picture','catalog_photo','group_box','separator','spacer','tab_view','tab_view_item','scrolled_view','simple_list','placeholder'}
local Node={}
for _,k in ipairs(kinds) do VF[k]=function(_,p) p=p or {}; p.__kind=k; if not getmetatable(p) then setmetatable(p,{__index=Node}) end return p end end
function Node.addChild(s,c) s[#s+1]=c end
for _,k in ipairs{'control_spacing','label_spacing','dialog_spacing'} do VF[k]=function() return ({control_spacing=6,label_spacing=4,dialog_spacing=10})[k] end end
VF.dialog_spacing=function() return 10 end
LrView.osFactory=function() return setmetatable({},class('viewFactory',VF)) end
function LrView.bind(a) return {__bind=true,kind='bind',args=type(a)=='table' and a or {key=a}} end
function LrView.share(n) return {__share=n} end
function LrView.conditionalItem(c,v) if c then return v end end
LrView.kIgnoredView={__kind='ignored'}
local LrDialogs={}
function LrDialogs.message(a,b,c) note('dialog',tostring(a)..' | '..tostring(b)); H.ask{title=tostring(a or ''),text=tostring(b or ''),buttons={'ok'},labels={'OK'}} end
LrDialogs.messageWithDoNotShow=function(t) LrDialogs.message(t.message,t.info) end
function LrDialogs.showBezel(s) js('toast',tostring(s)) end
function LrDialogs.showError(s) LrDialogs.message('ERROR',s) end
function LrDialogs.confirm(a,b,ok,cancel,other) note('confirm',tostring(a)..' | '..tostring(b)); local bs,ls={'ok','cancel'},{ok or 'OK',cancel or 'Cancel'}; if other then bs[3]='other'; ls[3]=other end return H.ask{title=tostring(a or ''),text=tostring(b or ''),buttons=bs,labels=ls} end
LrDialogs.promptForActionWithDoNotShow=function(t) local bs,ls={},{} for i,v in ipairs(t.verbBtns or {}) do bs[i]=v.verb; ls[i]=v.label end return H.ask{title=tostring(t.message),text=tostring(t.info or ''),buttons=bs,labels=ls} end
LrDialogs.attachErrorDialogToFunctionContext=function() end
LrDialogs.resetDoNotShowFlag=function() end
LrDialogs.runOpenPanel=function() return nil end; LrDialogs.runSavePanel=function() return nil end
function LrDialogs.stopModalWithResult(view,r) note('stopModal',tostring(r)); H.modalResult=r end
function LrDialogs.presentModalDialog(a,b) local d=type(a)=='table' and a.contents and a or b or a; note('modal',tostring(d.title)); return H.modalwindow(d) end
function LrDialogs.presentFloatingDialog(pl,d) note('floating',tostring(d.title)); H.dialogs[#H.dialogs+1]=d; if d.onShow then d.onShow{close=function() end,toFront=function() end} end LrTasks.startAsyncTask(function() H.modalwindow(d) end) end
local Prog=class('LrProgressScope',{setPortionComplete=function() end,setCaption=function(_,c) js('progress',tostring(c)) end,done=function() js('progress','') end,cancel=function(s) s.c=true end,isCanceled=function(s) return s.c or false end,setCancelable=function() end,setIndeterminate=function() end,attachToFunctionContext=function() end,isDone=function() return false end,setPausable=function() end,getPortionComplete=function() return 0 end})
local LrProgressScope=setmetatable({},{__call=function(_,t) return setmetatable({},Prog) end})
LrDialogs.showModalProgressDialog=function(t) return setmetatable({},Prog) end

---- catalogue and photos -----------------------------------------------------------------
local Photo,Catalog={},{}
local PhotoMT,CatMT=class('LrPhoto',Photo),class('LrCatalog',Catalog,{targetPhoto=function(c) return c:getTargetPhoto() end,targetPhotos=function(c) return c:getTargetPhotos() end})
local catalog=setmetatable({photos={},path=cfg.home..'/cat.lrcat',hasWriteAccess=false},CatMT)
H.catalog=catalog
function H.addPhoto(t) t.plugin=t.plugin or {}; t.catalog=catalog; t.localIdentifier=#catalog.photos+1; catalog.photos[#catalog.photos+1]=setmetatable(t,PhotoMT); return t end
local function copy(t) if type(t)~='table' then return t end local r={} for k,v in pairs(t) do r[k]=copy(v) end return r end
H.copy=copy
function Photo.getDevelopSettings(s) return copy(s.settings) end
function Photo.applyDevelopSettings(s,t,n,fl) note('apply',(n or '?')); for k,v in pairs(t) do s.settings[k]=copy(v) end s.rev=(s.rev or 0)+1; if cfg.showapply then local ks={} for k,v in pairs(t) do ks[#ks+1]=k..'='..(type(v)=='table' and ser(v) or tostring(v)) end table.sort(ks); io.stderr:write('APPLY '..tostring(n)..': '..table.concat(ks,' '):sub(1,cfg.showapply)..'\n') end end
function Photo.applyDevelopPreset(s,p) note('applyPreset',tostring(p.name)); for k,v in pairs(p.settings or {}) do s.settings[k]=copy(v) end end
function Photo.getRawMetadata(s,k) if k==nil then return copy(s.raw) end local v=s.raw[k]; if v==nil and k~='customMetadata' then note('raw?',tostring(k)) end return v end
function Photo.getFormattedMetadata(s,k) if k==nil then return copy(s.fmt) end local v=s.fmt[k]; if v==nil then note('fmt?',tostring(k)) end return v end
function Photo.getPropertyForPlugin(s,pl,k) if k==nil then return copy(s.plugin) end return s.plugin[k] end
function Photo.setPropertyForPlugin(s,pl,k,v) s.plugin[k]=v end
function Photo.setRawMetadata(s,k,v) s.raw[k]=v end
function Photo.addDevelopSnapshot() end
function Photo.type() return 'LrPhoto' end
function Photo.requestJpegThumbnail(s,w,h,cb) note('thumb',w..'x'..h); LrTasks.startAsyncTask(function() local p=H.render(s,{LR_size_maxHeight=h,LR_size_maxWidth=w,LR_format='JPEG',LR_export_colorSpace='sRGB'}); cb(LrFileUtils.readFile(p)) end); return {} end
-- the roll being worked on; removed photos keep their number but are never offered again
local function there(l) local r={} for _,p in ipairs(l) do if not rawget(p,'gone') then r[#r+1]=p end end return r end
function H.select(ids) local r={} for i,id in ipairs(ids) do r[i]=catalog.photos[id] end catalog.sel=r; local a=catalog.active; for _,p in ipairs(r) do if p==a then return end end catalog.active=r[1] end
function Catalog.getTargetPhotos(s) return there(rawget(s,'sel') or s.photos) end
function Catalog.getTargetPhoto(s) return s.active or s:getTargetPhotos()[1] end
function Catalog.getAllPhotos(s) return there(s.photos) end
Catalog.getMultipleSelectedOrAllPhotos=Catalog.getTargetPhotos
function Catalog.withWriteAccessDo(s,n,f,t) note('write',n); s.hasWriteAccess=true; f({}); s.hasWriteAccess=false; return 'executed' end
Catalog.withPrivateWriteAccessDo=function(s,f,t) if type(f)=='string' then f=t end s.hasWriteAccess=true; f({}); s.hasWriteAccess=false; return 'executed' end
Catalog.withProlongedWriteAccessDo=function(s,t) t.func({},setmetatable({},Prog)); return 'executed' end
function Catalog.setSelectedPhotos(s,p) s.active=p; js('select',tostring(p.localIdentifier)) end
function Catalog.getActiveSources() return {} end
function Catalog.getPath(s) return s.path end
local function batch(get) return function(s,ph,keys) local r={} for _,p in ipairs(ph) do r[p]={}; if not keys then r[p]=p[get](p) else for _,k in ipairs(keys) do r[p][k]=p[get](p,k) end end end return r end end
Catalog.batchGetRawMetadata=batch('getRawMetadata'); Catalog.batchGetFormattedMetadata=batch('getFormattedMetadata')
function Catalog.batchGetPropertyForPlugin(s,ph,pl,keys) local r={} for _,p in ipairs(ph) do r[p]=keys and {} or copy(p.plugin); for _,k in ipairs(keys or {}) do r[p][k]=p.plugin[k] end end return r end
function Catalog.createVirtualCopies() note('MISSING','virtual copies') return {} end
local LrApplication={activeCatalog=function() return catalog end,versionTable=function() return {major=14,minor=4,revision=0,build=1} end,versionString=function() return '14.4' end,macAddressHash=function() return 'lrhost-'..cfg.machine end,serialNumberHash=function() return 'lrhost-'..cfg.machine end,isTrial=function() return false end,purchaseSource=function() return 'other' end}
do local list=loadstring('return '..(js('presets') or '{}'))(); local folders,by={},{}; H.presetsByUuid={}
  local P=class('LrDevelopPreset',{getName=function(p) return p.name end,getUuid=function(p) return p.uuid end,getSetting=function(p) return copy(p.settings) end}); local F=class('LrDevelopPresetFolder',{getName=function(f) return f.name end,getPath=function(f) return f.name end,getDevelopPresets=function(f) return {unpack(f.presets)} end})
  for _,p in ipairs(list) do setmetatable(p,P); H.presetsByUuid[p.uuid]=p; local f=by[p.group]; if not f then f=setmetatable({name=p.group,presets={}},F); by[p.group]=f; folders[#folders+1]=f end f.presets[#f.presets+1]=p end; H.presetFolders=folders end
function LrApplication.developPresetFolders() return {unpack(H.presetFolders)} end
function LrApplication.addDevelopPresetForPlugin(pl,n,s) return {name=n,settings=copy(s),getName=function(p) return p.name end,getUuid=function() return n end} end
function LrApplication.getDevelopPresetsForPlugin() return {} end
function LrApplication.developPresetByUuid(u) return H.presetsByUuid and H.presetsByUuid[u] end
local LrApplicationView={getCurrentModuleName=function() return H.module or 'develop' end,switchToModule=function(m) H.module=m end,showView=function(v) note('view',tostring(v)) end,showSecondaryView=function() end,getSecondaryViewName=function() end,isSecondaryDisplayOn=function() return false end,zoomToOneToOne=function() end,toggleZoom=function() end,zoomIn=function() end,zoomOut=function() end}
local LrDevelopController={}
function LrDevelopController.getValue(k) return (catalog.active or catalog.photos[1]).settings[k] end
function LrDevelopController.setValue(k,v) (catalog.active or catalog.photos[1]).settings[k]=v; (catalog.active or catalog.photos[1]).rev=((catalog.active or catalog.photos[1]).rev or 0)+1 end
function LrDevelopController.addAdjustmentChangeObserver() end
for _,k in ipairs{'revealAdjustedControls','revealPanel','selectTool','resetAllDevelopAdjustments','setTrackingDelay','startTracking','stopTracking','setMultipleAdjustmentThreshold','resetCrop','resetMasking'} do LrDevelopController[k]=function() end end
function LrDevelopController.getSelectedTool() return 'loupe' end
function LrDevelopController.getProcessVersion() return 'Version 6' end
function LrDevelopController.setProcessVersion() end
---- export: the renderer is supplied by the host -------------------------------------------
local Rend=class('LrExportRendition',{waitForRender=function(s) local ok,p=copcall(H.render,s.photo,s.settings,s.destinationPath); if ok then s.destinationPath=p return true,p end return false,tostring(p) end,skipRender=function() end,uploadFailed=function() end,recordPublishedPhotoId=function() end})
local Exp=class('LrExportSession',{countRenditions=function(s) return #s.p.photosToExport end,doExportOnCurrentTask=function(s) for _,r in s:renditions{} do r:waitForRender() end end,doExportOnNewTask=function(s) LrTasks.startAsyncTask(function() for _,r in s:renditions{} do r:waitForRender() end end) end,photoSet=function(s) return s.p.photosToExport end})
getmetatable(setmetatable({},Exp)).__index=(function(old) return function(s,k)
  if k=='renditions' or k=='photosToExport' then note('sdk','LrExportSession:'..k) return function(s) local i=0 return function() i=i+1 local p=s.p.photosToExport[i]; if not p then return nil end if k=='photosToExport' then return i,p end return i,setmetatable({photo=p,settings=s.p.exportSettings,destinationPath=nil},Rend) end end end return old(s,k) end end)(Exp.__index)
local LrExportSession=setmetatable({},{__call=function(_,p) note('export',ser(p.exportSettings)) return setmetatable({p=p},Exp) end})
local function http(m,u,body,headers) note('http-'..m,u); local id=js('http',H.json{method=m,url=u,body=body,headers=headers}); for i=1,600 do local r=js('httpResult',id); if r then r=assert(loadstring('return '..r))(); if r.error then return nil,{error={errorCode='networkConnectionLost',name=r.error}} end return r.body,{status=r.status} end LrTasks.sleep(.05) end return nil,{error={errorCode='timedOut',name='timeout'}} end
local LrHttp={get=function(u,h) return http('get',u,nil,h) end,post=function(u,b,h) return http('post',u,b,h) end,openUrlInBrowser=function(u) js('open',u) end}
local LrUndo={canUndo=function() return false end,canRedo=function() return false end,undo=function() end,redo=function() end}
local LrShell={revealInShell=function() end,openFilesInApp=function() end}
os.getenv=function(k) return k=='HOME' and cfg.home..'/home' or nil end; os.execute=function(c) return H.exec(c) end; os.time=os.time; io.popen=function(c) error('no shell here: '..c) end
local mods={LrTasks=api('LrTasks',LrTasks),LrFunctionContext=api('LrFunctionContext',LrFunctionContext),LrBinding=api('LrBinding',LrBinding),LrPathUtils=api('LrPathUtils',LrPathUtils),LrFileUtils=api('LrFileUtils',LrFileUtils),LrUUID=api('LrUUID',LrUUID),LrDate=api('LrDate',LrDate),LrStringUtils=api('LrStringUtils',LrStringUtils),LrColor=LrColor,LrErrors=api('LrErrors',LrErrors),LrLogger=LrLogger,LrSystemInfo=api('LrSystemInfo',LrSystemInfo),LrPrefs=api('LrPrefs',LrPrefs),LrView=api('LrView',LrView),LrDialogs=api('LrDialogs',LrDialogs),LrProgressScope=LrProgressScope,LrApplication=api('LrApplication',LrApplication),LrApplicationView=api('LrApplicationView',LrApplicationView),LrDevelopController=api('LrDevelopController',LrDevelopController),LrExportSession=LrExportSession,LrHttp=api('LrHttp',LrHttp),LrUndo=api('LrUndo',LrUndo),LrShell=api('LrShell',LrShell)}
function import(n) local m=mods[n]; if not m then note('MISSING','module '..tostring(n)) error('SDK module not provided: '..tostring(n),2) end return m end
function LOC(s,...) local t=s:gsub('^%$%$%$/[^=]*=','') local a={...}; t=t:gsub('%^(%d)',function(i) return tostring(a[tonumber(i)] or '') end) return t end
WIN_ENV=cfg.win and true or false; MAC_ENV=not WIN_ENV
_PLUGIN=setmetatable({path=cfg.plugin,id='com.nate.photographic.negative',enabled=true,hasResource=function(s,n) return LrFileUtils.exists(cfg.plugin..'/'..n)~=false end,resourceId=function(s,n) return cfg.plugin..'/'..n end},{__index=function(_,k) note('MISSING','_PLUGIN.'..tostring(k)) end})
package.path=cfg.plugin..'/?.lua'
table.insert(package.loaders,2,function(n) local f=n:match('^(.*)%.lua$'); if f then return loadfile(cfg.plugin..'/'..f..'.lua') end end)
return H
