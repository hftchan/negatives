// The same picture maths as camraw.js, on the phone's GPU: every slider move redraws the whole photo in one pass.
import{lookSpace,outMatrix}from'./camraw.js'
const VS=`#version 300 es
uniform vec4 rect,src;uniform vec4 rm;uniform vec2 ro;out vec2 uv;
void main(){vec2 q=vec2(gl_VertexID&1,gl_VertexID>>1);gl_Position=vec4(rect.xy+rect.zw*q,0,1);vec2 a=vec2(dot(rm.xy,q),dot(rm.zw,q))+ro;uv=mix(src.xy,src.zw,a);}`
const FS=`#version 300 es
precision highp float;precision highp sampler2D;precision highp sampler3D;
uniform sampler2D raw,tab;uniform sampler3D hsv,lut;uniform vec3 clipAt;uniform mat3 M,OUT,TO,FROM;uniform float e,bias,amount,extend,N,sat;uniform vec3 D;uniform ivec4 has;/*profile table, table is sRGB, look, main curve*/uniform ivec2 g;/*look gamma, profile curve*/
in vec2 uv;out vec4 o;
vec3 E(vec3 x){return mix(1.055*pow(max(x,1e-9),vec3(1./2.4))-.055,12.92*x,lessThanEqual(x,vec3(.0031308)));}
float E1(float x){return x<=.0031308?12.92*x:1.055*pow(x,1./2.4)-.055;}
vec3 L(vec3 x){return mix(pow((x+.055)/1.055,vec3(2.4)),x/12.92,lessThanEqual(x,vec3(.04045)));}
vec4 T(float x,float row){return texture(tab,vec2((clamp(x,0.,1.)*4096.+.5)/4097.,row));}
vec3 tone(vec3 c,vec4 pick){float a=max(c.r,max(c.g,c.b)),b=min(c.r,min(c.g,c.b)),d=a-b,fa=dot(T(a,.25),pick),fb=dot(T(b,.25),pick);return fb+(c-b)*(d>1e-7?(fa-fb)/d:0.);}
vec3 ge(vec3 x){return g.x==0?x:g.x==2?pow(x,vec3(1./1.8)):g.x==3?pow(x,vec3(1./2.2)):E(x);}
vec3 gd(vec3 x){return g.x==0?x:g.x==2?pow(x,vec3(1.8)):g.x==3?pow(x,vec3(2.2)):L(x);}
void main(){vec3 c=clamp(M*min(texture(raw,uv,bias).rgb,clipAt)*e,0.,1.);
  if(sat>=0.&&sat!=1.){const vec3 y3=vec3(.28804,.711874,.000086);float y=dot(c,y3);c=max(y+clamp(sat*(c-y),y3-1.,1.-y3),0.);}
  if(has.x==1){float X=max(c.r,max(c.g,c.b)),d=X-min(c.r,min(c.g,c.b)),h=d>0.?(X==c.r?(c.g-c.b)/d:X==c.g?2.+(c.b-c.r)/d:4.+(c.r-c.g)/d):0.;if(h<0.)h+=6.;float s=X>0.?d/X:0.,v=has.y==1?E1(X):X;
    vec3 t=texture(hsv,vec3((s*(D.x-1.)+.5)/D.x,h/6.+.5/D.y,(v*(D.z-1.)+.5)/D.z)).rgb;h=mod(h+t.r/60.,6.);s=clamp(s*t.g,0.,1.);v=clamp(v*t.b,0.,1.);if(has.y==1)v=L(vec3(v)).r;
    vec3 k=clamp(abs(mod(h+vec3(0,4,2),6.)-3.)-1.,0.,1.);c=v*mix(vec3(1),k,s);}
  if(g.y==1)c=tone(c,vec4(1,0,0,0));
  c=E(c);if(has.w==1)c=tone(c,vec4(0,1,0,0));
  c=vec3(T(c.r,.75).r,T(c.g,.75).g,T(c.b,.75).b);
  c=L(c);if(sat<0.)c=vec3(dot(c,vec3(.28804,.711874,.000086)));
  if(has.z==1){vec3 v=TO*c,q=clamp(v,0.,1.),i=ge(q),r=texture(lut,(i.bgr*(N-1.)+.5)/N).rgb,y=gd(clamp(i+amount*(r-i),0.,1.));c=clamp(FROM*(y+extend*(v-q)),0.,1.);}
  o=vec4(E(clamp(OUT*c,0.,1.)),1);}`
const ROT=[[[1,0,0,1],[0,0]],[[0,1,-1,0],[0,1]],[[-1,0,0,-1],[1,1]],[[0,-1,1,0],[1,0]]],tr=m=>[m[0],m[3],m[6],m[1],m[4],m[7],m[2],m[5],m[8]]
export function makeGPU(canvas){const gl=canvas.getContext('webgl2',{alpha:false,antialias:false,depth:false,powerPreference:'high-performance'});if(!gl)return null
  const p3=matchMedia('(color-gamut:p3)').matches&&'drawingBufferColorSpace'in gl;if(p3)gl.drawingBufferColorSpace='display-p3'
  const mips=!!(gl.getExtension('EXT_color_buffer_half_float')||gl.getExtension('EXT_color_buffer_float')),maxImg=(navigator.deviceMemory||4)>=8?16:8;let P,U,img=new Map(),d3=new Map(),tab,none,planOf=null,f32lut=false
  const sh=(t,s)=>{const x=gl.createShader(t);gl.shaderSource(x,s);gl.compileShader(x);if(!gl.getShaderParameter(x,gl.COMPILE_STATUS)&&!gl.isContextLost())throw Error(gl.getShaderInfoLog(x));return x}
  function init(){f32lut=!!gl.getExtension('OES_texture_float_linear');P=gl.createProgram();gl.attachShader(P,sh(gl.VERTEX_SHADER,VS));gl.attachShader(P,sh(gl.FRAGMENT_SHADER,FS));gl.linkProgram(P);if(!gl.getProgramParameter(P,gl.LINK_STATUS)&&!gl.isContextLost())throw Error(gl.getProgramInfoLog(P));gl.useProgram(P);U={};for(const n of['rect','src','rm','ro','raw','tab','hsv','lut','clipAt','M','OUT','TO','FROM','e','bias','amount','extend','N','sat','D','has','g'])U[n]=gl.getUniformLocation(P,n)
    gl.uniform1i(U.raw,0);gl.uniform1i(U.tab,1);gl.uniform1i(U.hsv,2);gl.uniform1i(U.lut,3);img.clear();d3.clear();planOf=null;tab=tex(gl.TEXTURE_2D);gl.bindVertexArray(gl.createVertexArray());gl.pixelStorei(gl.UNPACK_ALIGNMENT,1);none=cube(new Float32Array(3),1,1,1)}
  function tex(k,wrap=gl.CLAMP_TO_EDGE){const t=gl.createTexture();gl.bindTexture(k,t);gl.texParameteri(k,gl.TEXTURE_MIN_FILTER,gl.LINEAR);gl.texParameteri(k,gl.TEXTURE_MAG_FILTER,gl.LINEAR);gl.texParameteri(k,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);gl.texParameteri(k,gl.TEXTURE_WRAP_T,wrap);if(k===gl.TEXTURE_3D)gl.texParameteri(k,gl.TEXTURE_WRAP_R,gl.CLAMP_TO_EDGE);return t}
  function cube(a,w,h,d){gl.activeTexture(gl.TEXTURE2);const t=tex(gl.TEXTURE_3D,gl.REPEAT);gl.texImage3D(gl.TEXTURE_3D,0,f32lut?gl.RGB32F:gl.RGB16F,w,h,d,0,gl.RGB,gl.FLOAT,a);return t}
  const cached=(key,f)=>{let t=d3.get(key);if(!t){t=f();d3.set(key,t);if(d3.size>12){const k=d3.keys().next().value;gl.deleteTexture(d3.get(k));d3.delete(k)}}return t}
  init();let lost=()=>{};canvas.addEventListener('webglcontextlost',e=>e.preventDefault());canvas.addEventListener('webglcontextrestored',()=>{init();lost()})
  function put(id,im){gl.activeTexture(gl.TEXTURE0);const old=img.get(id);if(old)gl.deleteTexture(old.t);img.delete(id);while(img.size>=maxImg){const k=img.keys().next().value;gl.deleteTexture(img.get(k).t);img.delete(k)}const t=tex(gl.TEXTURE_2D);gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA16F,im.w,im.h,0,gl.RGBA,gl.HALF_FLOAT,im.a);if(mips){gl.generateMipmap(gl.TEXTURE_2D);gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR_MIPMAP_LINEAR)}img.set(id,{t,w:im.w,h:im.h})}
  /** o: {id, prof, plan, look, amount, src:[l,t,r,b], rot, rect:[x,y,w,h] in canvas pixels from the top left} */
  function draw(o,W=canvas.width,H=canvas.height,flip=1,srgb=!p3){const m=img.get(o.id);gl.viewport(0,0,W,H);gl.clearColor(.0863,.0863,.0863,1);gl.clear(gl.COLOR_BUFFER_BIT);if(!m)return false;img.delete(o.id);img.set(o.id,m)
    gl.activeTexture(gl.TEXTURE0);gl.bindTexture(gl.TEXTURE_2D,m.t);const q=o.plan,L=o.prof.look,K=o.look
    gl.activeTexture(gl.TEXTURE1);gl.bindTexture(gl.TEXTURE_2D,tab);if(planOf!==q){planOf=q;const a=new Float32Array(4097*8);for(let i=0;i<4097;i++){a[4*i]=o.prof.curve?.[i]??0;a[4*i+1]=q.main?.[i]??0;for(let c=0;c<3;c++)a[4*(4097+i)+c]=q.rgb[c][i]}gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA16F,4097,2,0,gl.RGBA,gl.FLOAT,a)}
    const hsv=L?cached(o.prof,()=>cube(L.t,L.S,L.H,L.V)):none,k3=K?cached(K.key,()=>cube(K.lut,K.n,K.n,K.n)):none/* both made before either is bound: making one uses slot 2 */;gl.activeTexture(gl.TEXTURE2);gl.bindTexture(gl.TEXTURE_3D,hsv);if(L)gl.uniform3f(U.D,L.S,L.H,L.V)
    if(K){const s=lookSpace(K);gl.uniformMatrix3fv(U.TO,false,tr(s.to));gl.uniformMatrix3fv(U.FROM,false,tr(s.from));gl.uniform1f(U.amount,o.amount??1);gl.uniform1f(U.extend,K.gamut?1:0);gl.uniform1f(U.N,K.n)}gl.activeTexture(gl.TEXTURE3);gl.bindTexture(gl.TEXTURE_3D,k3)
    gl.uniform4i(U.has,L?1:0,L?.srgb?1:0,K?1:0,q.main?1:0);gl.uniform2i(U.g,K?K.gamma:1,o.prof.curve?1:0);gl.uniform3fv(U.clipAt,q.n);gl.uniformMatrix3fv(U.M,false,tr(q.M));gl.uniformMatrix3fv(U.OUT,false,tr(outMatrix(!srgb)));gl.uniform1f(U.e,q.e);gl.uniform1f(U.sat,q.sat??1);gl.uniform1f(U.bias,-.5)
    const[x,y,w,h]=o.rect;gl.uniform4f(U.rect,2*x/W-1,flip*(1-2*y/H),2*w/W,flip*-2*h/H);gl.uniform4fv(U.src,o.src);const r=ROT[o.rot&3];gl.uniform4fv(U.rm,r[0]);gl.uniform2fv(U.ro,r[1]);gl.drawArrays(gl.TRIANGLE_STRIP,0,4);return true}
  /** draw into memory (for tests): top row first, sRGB */
  function read(o,W,H){const t=gl.createTexture(),f=gl.createFramebuffer();gl.activeTexture(gl.TEXTURE4);gl.bindTexture(gl.TEXTURE_2D,t);gl.texStorage2D(gl.TEXTURE_2D,1,gl.RGBA8,W,H);gl.bindFramebuffer(gl.FRAMEBUFFER,f);gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,t,0);draw({...o,rect:[0,0,W,H]},W,H,-1,true);const a=new Uint8Array(W*H*4);gl.readPixels(0,0,W,H,gl.RGBA,gl.UNSIGNED_BYTE,a);gl.bindFramebuffer(gl.FRAMEBUFFER,null);gl.deleteFramebuffer(f);gl.deleteTexture(t);return a}
  return{gl,p3,mips,put,draw,read,drop(id){const m=img.get(id);if(m){gl.deleteTexture(m.t);img.delete(id)}},clear(){gl.bindFramebuffer(gl.FRAMEBUFFER,null);gl.clearColor(.0863,.0863,.0863,1);gl.clear(gl.COLOR_BUFFER_BIT)},has:id=>img.has(id),size:id=>img.get(id),onlost:f=>lost=f}}
