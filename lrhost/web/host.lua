-- Runs the plug-in on the SDK stand-in and mirrors its windows to the page.
local H=assert(loadfile('/host/lrsdk.lua'))(assert(loadstring('return '..js('config')))())
LR=H
local LrTasks=import'LrTasks'; local LrColor=import'LrColor'
local J=H.json
local function plain(t) local r={} for k,v in pairs(t) do if type(v)~='function' and type(v)~='userdata' then r[k]=v end end return r end
---- rendering and helper programs live in JavaScript
function H.render(photo,s,dest)
  local lim=s.LR_size_doConstrain~=false and {s.LR_size_maxWidth or s.LR_size_maxHeight or 1024,s.LR_size_maxHeight or s.LR_size_maxWidth or 1024} or nil
  local dir=s.LR_export_destinationPathPrefix or '/state/user/files/temp'; js('mkdir',dir)
  local p=dest or (dir..'/'..photo.fmt.fileName:gsub('%.%w+$','')..'.tif')
  local q=J{id=photo.localIdentifier,settings=plain(photo.settings),space=s.LR_export_colorSpace or 'sRGB',size=lim,out=p}; local e=js('render',q); while e=='wait' do LrTasks.sleep(.02); e=js('render',q) end; if e then error(e,0) end
  return p
end
function H.exec(cmd) local r=js('exec',cmd); H.heavy=H.now; while r=='wait' do LrTasks.sleep(.004); r=js('exec',cmd) end return tonumber(r) or 1 end
---- page windows
local nodes,shown,win,asks={},{},nil,{}
function H.ask(t) t.id='a'..tostring(math.random(1,1e9)); if #t.buttons==0 then t.buttons={'ok'}; t.labels={'OK'} end js('ask',J(t)); if not coroutine.running() then return t.buttons[1] end while asks[t.id]==nil do LrTasks.sleep(.05) end return asks[t.id] end
function H.answer(id,v) asks[id]=v end
local function field(t,k) if type(k)=='table' then return (k.bind_to_object or t)[k.key] end return t and t[k] end
local function bound(v) return type(v)=='table' and rawget(v,'__bind') end
-- current value of a (possibly bound) property; obj is the inherited bind_to_object
local function get(v,obj)
  if not bound(v) then return v end
  local a,k=v.args,v.kind
  if k=='bind' then
    if a.keys then local t=a.bind_to_object or obj; local vals={}; for _,x in ipairs(a.keys) do vals[type(x)=='table' and (x.uniqueKey or x.key) or x]=field(t,x) end
      local r; if a.operation then r=a.operation(setmetatable({},{__index=t}),vals,true) end; if a.transform then r=a.transform(r,true) end return r end
    local t=a.bind_to_object or obj; local key=a.key or a[1]; local x=t and t[key]; if a.transform then x=a.transform(x,true) end return x
  end
  local n=#a; local t=obj; if n>0 and type(a[n])=='table' and not (k=='keyEquals' and n==2) then t=a[n]; n=n-1 end
  if k=='keyEquals' then return (a[3] or obj)[a[1]]==a[2] end
  if k=='keyIsNot' then return (a[3] or obj)[a[1]]~=a[2] end
  if k=='keyIsNotNil' then return t[a[1]]~=nil end
  if k=='keyIsNil' then return t[a[1]]==nil end
  if k=='negativeOfKey' then return not t[a[1]] end
  if k=='andAllKeys' then for i=1,n do if not t[a[i]] then return false end end return true end
  if k=='orAllKeys' then for i=1,n do if t[a[i]] then return true end end return false end
end
local function set(n,prop,v)
  local b=n.node[prop]; if not bound(b) then n.node[prop]=v return end
  local a=b.args; if b.kind~='bind' or a.keys and not a.key then return end
  if a.transform then v=a.transform(v,false); if v==(import'LrBinding').kUnsupportedDirection then return end end
  local t=a.bind_to_object or n.obj; if t then t[a.key or a[1]]=v end
end
local function rgb(c) if type(c)=='table' and rawget(c,'r') then return string.format('#%02x%02x%02x',math.floor(c.r*255+.5),math.floor(c.g*255+.5),math.floor(c.b*255+.5)) end end
local function text(v) if v==nil then return '' end if type(v)=='table' then return rgb(v) or '' end if type(v)=='number' then return (string.format('%.6g',v)) end return tostring(v) end
local function state(n)
  local d,o,k=n.node,n.obj,n.kind; local s={}
  local function g(p) local ok,v=pcall(get,d[p],o); if ok then return v end H.note('BIND-ERROR',k..'.'..p..' '..tostring(v)) end
  local vis,en=g'visible',g'enabled'; if vis==false or bound(d.visible) and not vis then s.hidden=true end; if en==false or bound(d.enabled) and not en then s.off=true end
  local t=g'title'; if t~=nil then s.title=text(t) end
  if k=='popup_menu' or k=='combo_box' or k=='simple_list' then local items,cur,grp,any={},g'value',{},false; for _,it in ipairs(g'items' or {}) do if type(it)=='table' and #it>0 then any=true; for _,x in ipairs(it) do items[#items+1]=x; grp[#items]=text(it.title) end else items[#items+1]=it; grp[#items]='' end end; n.items=items; if any then s.groups=grp end; if type(cur)=='table' and k=='simple_list' then cur=cur[1] end s.items={}; for i,it in ipairs(items) do local tt,v=it,it; if type(it)=='table' then tt=it.title; v=it.value; if it.separator then tt='—' end end s.items[i]=text(tt); local eq=d.value_equal and d.value_equal(v,cur) or v==cur; if eq then s.index=i end end; if k=='combo_box' then s.value=text(cur) end
  elseif k=='slider' then s.value=tonumber(g'value') or 0; s.min=tonumber(g'min') or 0; s.max=tonumber(g'max') or 1
  elseif k=='edit_field' or k=='password_field' then local v=g'value'; n.numeric=type(v)=='number' or type(g'min')=='number'; if d.value_to_string and type(d.value_to_string)=='function' then v=d.value_to_string(d,v) elseif type(v)=='number' and d.precision then v=string.format('%.'..d.precision..'f',v) end s.value=text(v)
  elseif k=='checkbox' then local v=g'value'; local on=d.checked_value; if on==nil then on=true end; s.on=v==on
  elseif k=='radio_button' then local v=g'value'; s.on=v==d.checked_value
  elseif k=='tab_view' then local v=g'value'; for i,c in ipairs(n.kids) do if nodes[c].node.identifier==v then s.index=i end end; s.index=s.index or n.tab or 1
  elseif k=='color_well' then s.value=rgb(g'value') or '#000000'
  elseif k=='picture' then s.value=text(g'value') end
  local tip=g'tooltip'; if tip then s.tip=text(tip) end
  local tc=g'text_color'; if type(tc)=='table' and rgb(tc) and rawget(tc,'name')==nil then s.color=rgb(tc) end
  return s
end
local function build(d,obj,out,inaccessory)
  if type(d)~='table' or not rawget(d,'__kind') or d.__kind=='ignored' then return end
  obj=rawget(d,'bind_to_object') or obj; local id=#nodes+1; local n={node=d,obj=obj,kind=d.__kind,kids={}}; nodes[id]=n
  local o={id=id,kind=d.__kind,kids={}}; if d.mouse_down or d.action then o.tap=true end; if type(d.font)=='string' then o.font=d.font elseif type(d.font)=='table' then o.font=d.font.name end; if d.integral then o.integral=true end; if d.immediate then o.immediate=true end; if type(d.width_in_chars)=='number' then o.chars=d.width_in_chars elseif type(d.width)=='number' then o.chars=d.width/8 end; if d.fill_horizontal then o.fill=true end
  if d.__kind=='slider' and bound(d.value) then
    local a=d.value.args; local key=a.key or a[1]
    if type(key)=='string' then o.sliderKey=key end
  end
  for i=1,table.maxn(d) do local c=build(d[i],obj,out); if c then o.kids[#o.kids+1]=c; n.kids[#n.kids+1]=c.id end end
  return o
end
function H.modalwindow(d)
  local prev,pn,ps=win,nodes,shown; nodes,shown,win={},{},{result=nil}; local me=win; H.modalResult=nil
  local root=build(d.contents,d.contents.bind_to_object); local acc=d.accessoryView and build(d.accessoryView,d.accessoryView.bind_to_object)
  me.roots={root and root.id or nil,acc and acc.id or nil}
  js('window',J{title=tostring(d.title or ''),root=root,accessory=acc,action=d.actionVerb and tostring(d.actionVerb) or 'OK',cancel=d.cancelVerb=='< exclude >' and '' or tostring(d.cancelVerb or 'Cancel'),other=d.otherVerb and tostring(d.otherVerb) or ''})
  while me.result==nil do local r=H.modalResult; if r~=nil then H.modalResult=nil; me.result=r else LrTasks.sleep(.05) end end
  js('closewindow',d.title); win,nodes,shown=prev,pn,ps; if win then js('reopen','') end
  return me.result
end
function H.refresh() if not win then return end local ch={}
  local function emit(id) local n=nodes[id]; if not n then return nil end local s=state(n); local j=J(s); if shown[id]~=j then shown[id]=j; s.id=id; ch[#ch+1]=s end; return s end
  local function walk(id)
    local n=nodes[id]; if not n then return end
    local s=emit(id); if not s or s.hidden then return end
    if n.kind=='tab_view' then
      local idx=s.index or 1
      for i,c in ipairs(n.kids) do if i==idx then walk(c) else emit(c) end end
      return
    end
    for _,c in ipairs(n.kids) do walk(c) end
  end
  if win.roots then for _,r in ipairs(win.roots) do if r then walk(r) end end else for id in ipairs(nodes) do walk(id) end end
  if #ch>0 then js('update',J(ch)) end end
local revs={}
-- photo settings are pushed IMMEDIATELY for 120Hz slider responsiveness; UI widget diffs are coalesced during active slider drags
local last,since=0,nil
H.afterstep=function(soon,now)
  for _,p in ipairs(H.catalog.photos) do if revs[p.localIdentifier]~=(rawget(p,'rev') or 0) then revs[p.localIdentifier]=rawget(p,'rev') or 0; js('settings',J{id=p.localIdentifier,settings=plain(p.settings)}) end end
  since=since or now; local working=now-(H.heavy or 0)<.2; local sliding=now-(H.sliding or 0)<.15
  local gap=sliding and .06 or (working and .04 or .008)
  if now-last<gap then return last+gap end; if soon and not sliding and now-since<.025 then return now end; last,since=now,nil
  H.refresh() end
---- what the page can do
local function task(f) LrTasks.startAsyncTask(f) end
function H.event(id,what,v)
  local n=nodes[id]; if not n then return end; local d,k=n.node,n.kind
  if what=='tap' then local f=d.action or d.mouse_down; if f then task(function() f(d) end) end return end
  task(function()
    if k=='popup_menu' or k=='combo_box' or k=='simple_list' then if type(v)=='number' then local it=n.items[v]; if type(it)=='table' then it=it.value end; if k=='simple_list' and type(get(d.value,n.obj))=='table' then it={it} end set(n,'value',it) else set(n,'value',v) end
    elseif k=='edit_field' or k=='password_field' then
      if type(d.string_to_value)=='function' then v=d.string_to_value(d,v) elseif n.numeric then v=tonumber(v); if not v then shown[id]=nil return end; local lo,hi=tonumber(get(d.min,n.obj)),tonumber(get(d.max,n.obj)); if lo then v=math.max(lo,v) end if hi then v=math.min(hi,v) end end
      if type(d.validate)=='function' then local ok,nv,msg=d.validate(d,v); if not ok then shown[id]=nil; if msg then js('toast',tostring(msg)) end return end if nv~=nil then v=nv end end
      set(n,'value',v)
    elseif k=='slider' then H.sliding=H.now; if d.integral then v=math.floor(v+.5) end set(n,'value',v)
    elseif k=='checkbox' then local on,off=d.checked_value,d.unchecked_value; if on==nil then on=true end if off==nil then off=false end; if v then set(n,'value',on) else set(n,'value',off) end; if d.action then d.action(d) end
    elseif k=='radio_button' then set(n,'value',d.checked_value); if d.action then d.action(d) end
    elseif k=='tab_view' then n.tab=v; local c=nodes[n.kids[v]]; if c and c.node.identifier~=nil then set(n,'value',c.node.identifier) end
    elseif k=='color_well' then set(n,'value',LrColor(v[1],v[2],v[3])) end
    shown[id]=nil end)
end
function H.close(r) if win then win.result=r end end
-- a lens without contacts records no aperture. Lightroom then answers nil, never 0; Roll Analysis stops on a 0
local function known(x) x=tonumber(x); return x and x>0 and x or nil end
function H.add(t)
  local w,h=t.width,t.height
  local p=H.addPhoto{raw={path='/raw/'..t.name,fileFormat='RAW',width=w,height=h,dimensions={width=w,height=h},croppedWidth=w,croppedHeight=h,croppedDimensions={width=w,height=h},isVirtualCopy=false,isVideo=false,uuid=js('uuid'),rating=0,aspectRatio=w/h,orientation='AB',editCount=0,isoSpeedRating=known(t.iso),aperture=known(t.aperture),shutterSpeed=known(t.shutter),focalLength=known(t.focal)},
    fmt={fileName=t.name,cameraMake=t.make,cameraModel=t.model,fileType='Raw',dimensions=w..' x '..h,croppedDimensions=w..' x '..h,folderName='iPhone',copyName='',lens=t.lens},
    settings={ProcessVersion='11.0',CameraProfile='Adobe Standard',WhiteBalance='As Shot',Temperature=t.temperature,Tint=t.tint,Exposure2012=0,Contrast2012=0,Highlights2012=0,Shadows2012=0,Whites2012=0,Blacks2012=0,Clarity2012=0,Vibrance=0,Saturation=0,ConvertToGrayscale=false,ToneCurvePV2012={0,0,255,255},ToneCurvePV2012Red={0,0,255,255},ToneCurvePV2012Green={0,0,255,255},ToneCurvePV2012Blue={0,0,255,255},CropLeft=0,CropRight=1,CropTop=0,CropBottom=1,CropAngle=0,orientation='AB',Sharpness=40,ColorNoiseReduction=25,LuminanceSmoothing=0}}
  return p.localIdentifier
end
-- crop and white balance set on the page, as Lightroom's own tools would
function H.prepare(id,t) local p=H.catalog.photos[id]; for k,v in pairs(t) do p.settings[k]=v end; local s=p.settings; local w,h=math.floor((s.CropRight-s.CropLeft)*p.raw.width),math.floor((s.CropBottom-s.CropTop)*p.raw.height)
  p.fmt.croppedDimensions=w..' x '..h; p.raw.croppedDimensions={width=w,height=h}; p.raw.croppedWidth,p.raw.croppedHeight=w,h; p.rev=(rawget(p,'rev') or 0)+1 end
local function chunk(f) task(function() js('busy','1'); local ok,e=H.pcall(assert(loadfile(cfgplugin..'/'..f))); js('busy','0'); if not ok then js('error',tostring(e)) end end) end
cfgplugin=H.cfg.plugin
function H.init() chunk('PluginInitV3.lua') end
function H.menu(f) chunk(f) end
-- the plug-in's page in Lightroom's Plug-in Manager: licence, version, preferences
function H.manager() task(function() js('busy','1'); local ok,e=H.pcall(function() import'LrFunctionContext'.callWithContext('manager',function(ctx)
  local info=loadfile(cfgplugin..'/Info.lua')(); local P=loadfile(cfgplugin..'/'..info.LrPluginInfoProvider)(); local LrView=import'LrView'; local f,t=LrView.osFactory(),import'LrBinding'.makePropertyTable(ctx); if P.startDialog then P.startDialog(t) end
  local col={bind_to_object=t}; for _,k in ipairs{'sectionsForTopOfDialog','sectionsForBottomOfDialog'} do if P[k] then for _,s in ipairs(P[k](f,t) or {}) do local b={title=s.title,bind_to_object=s.bind_to_object or t}; for _,v in ipairs(s) do b[#b+1]=v end; col[#col+1]=f:group_box(b) end end end
  js('busy','0'); import'LrDialogs'.presentModalDialog{title='Plug-in',contents=f:column(col),actionVerb='Done',cancelVerb='< exclude >'}; if P.endDialog then P.endDialog(t) end end) end); js('busy','0'); if not ok then js('error',tostring(e)) end end) end
-- a photo's edits and what the plug-in remembers about it, as text; put back the next time the app starts
function H.snap(id) local p=H.catalog.photos[id]; return H.ser{settings=plain(p.settings),plugin=plain(p.plugin),fmt=p.fmt.croppedDimensions,w=p.raw.croppedWidth,h=p.raw.croppedHeight} end
function H.unsnap(id,s) local p,f=H.catalog.photos[id],loadstring('return '..s); local t=f and f(); if type(t)~='table' or type(t.settings)~='table' then return end; p.settings=t.settings; p.plugin=t.plugin or {}
  if t.w then p.fmt.croppedDimensions=t.fmt; p.raw.croppedDimensions={width=t.w,height=t.h}; p.raw.croppedWidth,p.raw.croppedHeight=t.w,t.h end; p.rev=(rawget(p,'rev') or 0)+1 end
function H.remove(id) local p=H.catalog.photos[id]; p.gone=true; if H.catalog.active==p then H.catalog.active=nil end end
function H.report() return table.concat(H.log,'\n') end
return 'ok'
