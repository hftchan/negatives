// Small camera-raw renderer after the public DNG specification: sensor data + DCP profile + develop settings -> image.
// Used for the plug-in's analysis and the on-screen preview. Lightroom does the final rendering.
const inv3=m=>{const[a,b,c,d,e,f,g,h,i]=m,D=a*(e*i-f*h)-b*(d*i-f*g)+c*(d*h-e*g);return[(e*i-f*h)/D,(c*h-b*i)/D,(b*f-c*e)/D,(f*g-d*i)/D,(a*i-c*g)/D,(c*d-a*f)/D,(d*h-e*g)/D,(b*g-a*h)/D,(a*e-b*d)/D]}
const mul=(a,b)=>{const r=[];for(let i=0;i<3;i++)for(let j=0;j<3;j++)r.push(a[3*i]*b[j]+a[3*i+1]*b[3+j]+a[3*i+2]*b[6+j]);return r}
const mv=(m,v)=>[0,1,2].map(i=>m[3*i]*v[0]+m[3*i+1]*v[1]+m[3*i+2]*v[2])
const XYZ2PP=[1.3459433,-.2556075,-.0511118,-.5445989,1.5081673,.0205351,0,0,1.2118128],PP2XYZ=inv3(XYZ2PP)
const XYZ2={sRGB:[3.1338561,-1.6168667,-.4906146,-.9787684,1.9161415,.0334540,.0719453,-.2289914,1.4052427],AdobeRGB:[1.9624274,-.6105343,-.3413404,-.9787684,1.9161415,.0334540,.0286869,-.1406752,1.3487655]}
export const enc=x=>x<=.0031308?12.92*x:1.055*Math.pow(x,1/2.4)-.055,dec=x=>x<=.04045?x/12.92:Math.pow((x+.055)/1.055,2.4)
const N=4096,table=f=>{const t=new Float32Array(N+2);for(let i=0;i<=N+1;i++)t[i]=f(Math.min(i/N,1));return t},at=(t,x)=>{x=x<=0?0:x>=1?N:x*N;const i=x|0;return t[i]+(t[i+1]-t[i])*(x-i)}
/** half float bits -> number */
export const HALF=(()=>{const t=new Float32Array(65536);for(let i=0;i<65536;i++){const e=i>>10&31,m=i&1023,v=e===0?m*2**-24:e===31?0:(1+m/1024)*2**(e-15);t[i]=i&32768?-v:v}return t})()
const ENC=table(x=>enc(x)),DEC=table(dec)
const encf=x=>x<.02?enc(Math.max(x,0)):at(ENC,x)
// colour temperature and tint: Robertson's method, as in the DNG SDK
const ROB=[0,.18006,.26352,-.24341,10,.18066,.26589,-.25479,20,.18133,.26846,-.26876,30,.18208,.27119,-.28539,40,.18293,.27407,-.30470,50,.18388,.27709,-.32675,60,.18494,.28021,-.35156,70,.18611,.28342,-.37915,80,.18740,.28668,-.40955,90,.18880,.28997,-.44278,100,.19032,.29326,-.47888,125,.19462,.30141,-.58204,150,.19962,.30921,-.70471,175,.20525,.31647,-.84901,200,.21142,.32312,-1.0182,225,.21807,.32909,-1.2168,250,.22511,.33439,-1.4512,275,.23247,.33904,-1.7298,300,.24010,.34308,-2.0637,325,.24792,.34655,-2.4681,350,.25591,.34951,-2.9641,375,.26400,.35200,-3.5814,400,.27218,.35407,-4.3633,425,.28039,.35577,-5.3762,450,.28863,.35714,-6.7262,475,.29685,.35823,-8.5955,500,.30505,.35907,-11.324,525,.31320,.35968,-15.628,550,.32129,.36011,-23.325,575,.32931,.36038,-40.770,600,.33724,.36051,-116.45]
const rb=i=>ROB.slice(4*i,4*i+4),dir=t=>{const h=Math.hypot(1,t);return[1/h,t/h]},NR=ROB.length/4
export function tt2xy(T,tint){const r=1e6/T,off=tint/-3000;let i=0;while(i<NR-2&&r>=rb(i+1)[0])i++;const a=rb(i),b=rb(i+1),f=(b[0]-r)/(b[0]-a[0]);let u=a[1]*f+b[1]*(1-f),v=a[2]*f+b[2]*(1-f);const p=dir(a[3]),q=dir(b[3]);let e=[p[0]*f+q[0]*(1-f),p[1]*f+q[1]*(1-f)];const h=Math.hypot(...e);u+=e[0]/h*off;v+=e[1]/h*off;return[1.5*u/(u-4*v+2),v/(u-4*v+2)]}
export function xy2tt([x,y]){const u=2*x/(1.5-x+6*y),v=3*y/(1.5-x+6*y);let last=0;for(let i=1;i<NR;i++){const R=rb(i),d=dir(R[3]);let dt=-(u-R[1])*d[1]+(v-R[2])*d[0];if(dt<=0||i===NR-1){dt=-Math.min(dt,0);const Q=rb(i-1),f=i===1?0:dt/(last+dt),p=dir(Q[3]);let e=[p[0]*f+d[0]*(1-f),p[1]*f+d[1]*(1-f)];const h=Math.hypot(...e),uu=u-(Q[1]*f+R[1]*(1-f)),vv=v-(Q[2]*f+R[2]*(1-f));return[1e6/(Q[0]*f+R[0]*(1-f)),(uu*e[0]+vv*e[1])/h*-3000]}last=dt}}
const xyz=([x,y])=>[x/y,1,(1-x-y)/y]
const BR=[.8951,.2664,-.1614,-.7502,1.7135,.0367,.0389,-.0685,1.0296],adapt=w=>{const a=mv(BR,[.9642,1,.8249]),b=mv(BR,w);return mul(inv3(BR),mul([a[0]/b[0],0,0,0,a[1]/b[1],0,0,0,a[2]/b[2]],BR))}
export function parseDCP(buf){const d=new DataView(buf.buffer||buf,buf.byteOffset||0,buf.byteLength),n=d.getUint16(8,true),S=[0,1,1,2,4,8,1,1,2,4,8,4,8],tags={};for(let i=0;i<n;i++){const o=10+12*i,t=d.getUint16(o,true),y=d.getUint16(o+2,true),c=d.getUint32(o+4,true),z=S[y]*c,p=z>4?d.getUint32(o+8,true):o+8;tags[t]={type:y,count:c,data:new Uint8Array(d.buffer.slice(d.byteOffset+p,d.byteOffset+p+z))}}
  const rat=t=>{const v=new DataView(tags[t].data.buffer);return Array.from({length:tags[t].count},(_,i)=>v.getInt32(8*i,true)/v.getInt32(8*i+4,true))},fl=t=>new Float32Array(tags[t].data.buffer),u=t=>new DataView(tags[t].data.buffer).getUint32(0,true),str=t=>new TextDecoder().decode(tags[t].data).replace(/\0.*$/s,'')
  const p={tags,name:str(50936),camera:str(50708),CM:[rat(50721),rat(50722)],curve:null,bl:tags[51109]?rat(51109)[0]:0,look:null}
  if(tags[50940]){const c=fl(50940);p.curve=table(x=>{let i=0;while(i<c.length-4&&x>c[i+2])i+=2;return c[i+1]+(c[i+3]-c[i+1])*(x-c[i])/(c[i+2]-c[i])})}
  if(tags[50981]){const v=new DataView(tags[50981].data.buffer);p.look={H:v.getUint32(0,true),S:v.getUint32(4,true),V:v.getUint32(8,true),t:fl(50982),srgb:!!tags[51108]&&u(51108)===1}}
  return p}
const cmAt=(p,xy)=>{const T=Math.min(Math.max(xy2tt(xy)[0],2850),6500),g=(1/T-1/6500)/(1/2850-1/6500);return p.CM[0].map((v,i)=>v*g+p.CM[1][i]*(1-g))}
export function neutral2xy(p,n){let xy=[.3457,.3585];for(let k=0;k<30;k++){const X=mv(inv3(cmAt(p,xy)),n),s=X[0]+X[1]+X[2],q=[X[0]/s,X[1]/s];if(Math.abs(q[0]-xy[0])+Math.abs(q[1]-xy[1])<1e-7)return q;xy=q}return xy}
/** Cut the crop out of a half-float RGBA picture and average it down to fit a box. */
export function cut(im,s,size){const x0=(s.CropLeft??0)*im.w|0,y0=(s.CropTop??0)*im.h|0,cw=Math.max(1,((s.CropRight??1)*im.w|0)-x0),ch=Math.max(1,((s.CropBottom??1)*im.h|0)-y0),f=size?Math.min(1,size[0]/cw,size[1]/ch):1,W=Math.max(1,Math.round(cw*f)),H=Math.max(1,Math.round(ch*f)),o=new Float32Array(W*H*3),a=im.a
  for(let y=0;y<H;y++){const j0=y*ch/H|0,j1=Math.max(j0+1,(y+1)*ch/H|0);for(let x=0;x<W;x++){const k0=x*cw/W|0,k1=Math.max(k0+1,(x+1)*cw/W|0);let r=0,g=0,b=0;for(let j=j0;j<j1;j++){let q=4*((y0+j)*im.w+x0+k0);for(let k=k0;k<k1;k++,q+=4){r+=HALF[a[q]];g+=HALF[a[q+1]];b+=HALF[a[q+2]]}}const n=(j1-j0)*(k1-k0),q=3*(y*W+x);o[q]=r/n;o[q+1]=g/n;o[q+2]=b/n}}return{w:W,h:H,a:o}}
/** Point curve as Lightroom draws it: natural cubic spline through [x,y,x,y...] in 0..255. */
export function curve(pts){const x=[],y=[];for(let i=0;i<pts.length;i+=2){x.push(pts[i]/255);y.push(pts[i+1]/255)}const n=x.length,m=new Array(n).fill(0)
  if(n>2){const u=[0],q=[0];for(let i=1;i<n-1;i++){const s=(x[i]-x[i-1])/(x[i+1]-x[i-1]),p=s*q[i-1]+2;q[i]=(s-1)/p;u[i]=(6*((y[i+1]-y[i])/(x[i+1]-x[i])-(y[i]-y[i-1])/(x[i]-x[i-1]))/(x[i+1]-x[i-1])-s*u[i-1])/p}for(let i=n-2;i>0;i--)m[i]=q[i]*m[i+1]+u[i]}
  return table(v=>{if(v<=x[0])return y[0];if(v>=x[n-1])return y[n-1];let i=0;while(v>x[i+1])i++;const h=x[i+1]-x[i],a=(x[i+1]-v)/h,b=(v-x[i])/h;return Math.min(1,Math.max(0,a*y[i]+b*y[i+1]+((a*a*a-a)*m[i]+(b*b*b-b)*m[i+1])*h*h/6))})}
const flat=c=>c.flatMap(q=>typeof q==='string'?q.split(',').map(Number):[q])
export const wholeImage=m=>{const r=(m.CorrectionMasks||[]).map(c=>c.CorrectionRangeMask||{});return r.length===1&&r[0].Type===2&&String(r[0].LumRange).startsWith('0.000000 0.000000 1.000000 1.000000')}
/** Develop settings -> per-channel lookup, shared by the preview and by mergeCurves. */
function channels(s){const M=(s.MaskGroupBasedCorrections||[]).filter(wholeImage);return['Red','Green','Blue'].map(k=>[s['ToneCurvePV2012'+k],...M.map(m=>m[k+'Curve'])].filter(Boolean).map(c=>curve(flat(c))))}
function tone3(o,f,a){let r=a[o],g=a[o+1],b=a[o+2];const M=Math.max(r,g,b),m=Math.min(r,g,b),d=M-m,fM=f(M),fm=f(m),q=d>1e-9?(fM-fm)/d:0;a[o]=fm+(r-m)*q;a[o+1]=fm+(g-m)*q;a[o+2]=fm+(b-m)*q}
export function whiteXY(p,neutral,s){return s.WhiteBalance!=='As Shot'&&s.Temperature?tt2xy(s.Temperature,s.Tint||0):neutral2xy(p,neutral)}
const PRIM=[XYZ2.sRGB,XYZ2.AdobeRGB,XYZ2PP],P3=[2.4040448,-.9898658,-.3976292,-.8422267,1.7988438,.0160386,.0482051,-.0974288,1.2737690]
/** ProPhoto <-> the look table's own colour space */
export const lookSpace=l=>{const m=mul(PRIM[l.prim]||XYZ2PP,PP2XYZ);return{to:m,from:inv3(m)}}
/** how develop settings name their film look: by id, by table fingerprint or by name */
export const lookId=s=>s.Look?.UUID||s.Look?.Parameters?.RGBTable||s.Look?.Name||''
export const outMatrix=p3=>mul(p3?P3:XYZ2.sRGB,PP2XYZ)
// Camera Calibration, measured on Camera Raw 18.7 by the RAWmakase project (MIT, licenses/RAWmakase.txt).
// Per slider (red hue, red saturation, green, blue) at -100, -50, 50, 100: what each output channel gains from red (a) and blue (b); green balances them, so grey stays grey.
const CAL=[[.0257,-.1685,.2119,.0985,-.0398,-.2825,.004,-.0857,.1019,.0506,-.0145,-.1443,-.0446,.0866,-.1087,-.0354,.0326,.1309,-.0738,.1752,-.2156,-.0786,.0518,.2664],
  [-.196,.2131,.2123,.0576,.0569,-.3492,-.1063,.1054,.1039,.0329,.0339,-.1763,.0643,-.1029,-.1085,-.0169,-.0148,.1614,.1455,-.206,-.2114,-.0375,-.0406,.3279],
  [-.2924,.0345,-.0296,-.1393,.0177,.3133,-.155,.016,-.0179,-.0669,.015,.1557,.1194,-.0144,.0137,.081,.003,-.1671,.2611,-.0265,.0288,.1568,-.005,-.3291],
  [-.3696,.0381,.0365,.0095,.0117,-.3949,-.192,.0186,.0163,.0087,.0112,-.1985,.1531,-.0175,-.0208,.0067,.0082,.1843,.3272,-.0335,-.0377,.0124,.0064,.3774],
  [.3445,-.0652,.0068,-.6632,.3938,-.0512,.1616,-.0324,.0038,-.3225,.1996,-.0282,-.2003,.0306,-.0067,.3409,-.1808,.0048,-.3802,.0665,-.0078,.6706,-.3789,.0161],
  [-.403,.0028,.0029,.3526,.3545,-.0531,-.2086,.0006,0,.1795,.1817,-.0305,.1706,.0007,-.0031,-.1633,-.1654,.0116,.3629,-.0002,-.0044,-.3399,-.3308,.0325]],CALKEYS=['RedHue','RedSaturation','GreenHue','GreenSaturation','BlueHue','BlueSaturation']
/** the plug-in's colour models (Basic, Frontier, Noritsu) are made of these: a matrix for linear sRGB primaries, or null */
export function calibration(s){const m=[1,0,0,0,1,0,0,0,1];let any=false;CALKEYS.forEach((k,i)=>{const v=Math.max(-1,Math.min(1,(+s[k]||0)/100));if(!v)return;any=true;const x=Math.abs(v)*2,far=v<0?0:3,near=v<0?1:2,A=q=>x<=1?CAL[i][6*near+q]*x:CAL[i][6*near+q]*(2-x)+CAL[i][6*far+q]*(x-1);for(let r=0;r<3;r++){const a=A(r),b=A(3+r);m[3*r]+=a;m[3*r+1]-=a+b;m[3*r+2]+=b}});return any?m:null}
/** Everything the renderer needs for one photo's settings: numbers and 1D tables. */
export function plan(p,neutral,s){const xy=whiteXY(p,neutral,s),C=cmAt(p,xy);let n=mv(C,xyz(xy));const mx=Math.max(...n);n=n.map(v=>v/mx);let M=mul(XYZ2PP,mul(adapt(xyz(xy)),inv3(C)));const w=mv(M,n);M=M.map((v,i)=>v/w[i/3|0]);const cal=calibration(s);if(cal){const P=mul(XYZ2PP,inv3(XYZ2.sRGB));M=mul(mul(P,mul(cal,inv3(P))),M)}
  const main=s.ToneCurvePV2012&&String(s.ToneCurvePV2012)!=='0,0,255,255'?curve(flat(s.ToneCurvePV2012)):null,ch=channels(s),rgb=ch.map(c=>table(x=>c.reduce((v,t)=>at(t,v),x)));return{n,M,e:2**(p.bl+(+s.Exposure2012||0)),main,rgb,sat:s.ConvertToGrayscale?-1:Math.max(0,Math.min(2,1+(+s.Saturation||0)/100))/* -1: black and white */}}
/** camera RGB -> encoded ProPhoto-primaries image after white balance, exposure, profile and curves */
export function render(im,p,neutral,s,look){const{n,M,e,main,rgb,sat}=plan(p,neutral,s),a=new Float32Array(im.a.length),L=p.look,cl=x=>x<0?0:x>1?1:x,K=look&&lookFn(look,+(s.Look?.Amount??1))
  for(let o=0;o<a.length;o+=3){const R=Math.min(im.a[o],n[0]),G=Math.min(im.a[o+1],n[1]),B=Math.min(im.a[o+2],n[2]);let r=cl((M[0]*R+M[1]*G+M[2]*B)*e),g=cl((M[3]*R+M[4]*G+M[5]*B)*e),b=cl((M[6]*R+M[7]*G+M[8]*B)*e)
    // Saturation belongs here, before any curve (measured by RAWmakase): on a negative it is part of the conversion
    if(sat>=0&&sat!==1){const y=.28804*r+.711874*g+.000086*b,S=(v,l)=>Math.max(0,y+Math.max(l-1,Math.min(1-l,sat*(v-y))));r=S(r,.28804);g=S(g,.711874);b=S(b,.000086)}
    if(L){const X=Math.max(r,g,b),d=X-Math.min(r,g,b);let h=d>0?(X===r?(g-b)/d:X===g?2+(b-r)/d:4+(r-g)/d):0;if(h<0)h+=6;const sa=X>0?d/X:0,v=L.srgb?encf(X):X
      let hp=h*L.H/6,h0=hp|0;const hf=hp-h0;h0%=L.H;const h1=(h0+1)%L.H,sp=sa*(L.S-1),s0=Math.min(sp|0,L.S-2),sf=sp-s0,vp=v*(L.V-1),v0=Math.min(vp|0,L.V-2),vf=vp-v0;let dh=0,ds=0,dv=0
      for(let k=0;k<8;k++){const W=(k&1?vf:1-vf)*(k&2?hf:1-hf)*(k&4?sf:1-sf),q=3*(((v0+(k&1))*L.H+(k&2?h1:h0))*L.S+s0+(k>>2));dh+=W*L.t[q];ds+=W*L.t[q+1];dv+=W*L.t[q+2]}
      h=(h+dh/60)%6;if(h<0)h+=6;const S=cl(sa*ds);let V=cl(v*dv);if(L.srgb)V=dec(V);const i=h|0,f=h-i,P=V*(1-S),Q=V*(1-S*f),T=V*(1-S*(1-f));[r,g,b]=[[V,T,P],[Q,V,P],[P,V,T],[P,Q,V],[T,P,V],[V,P,Q]][i%6]}
    a[o]=r;a[o+1]=g;a[o+2]=b;if(p.curve)tone3(o,x=>at(p.curve,x),a);for(let c=0;c<3;c++)a[o+c]=encf(a[o+c]);if(main)tone3(o,x=>at(main,x),a);for(let c=0;c<3;c++)a[o+c]=at(rgb[c],a[o+c]);if(sat<0)a[o]=a[o+1]=a[o+2]=encf(.28804*dec(a[o])+.711874*dec(a[o+1])+.000086*dec(a[o+2]));
    // measured against Camera Raw by the RAWmakase project: the look's 3D table comes after all curves
    if(K){for(let c=0;c<3;c++)a[o+c]=dec(a[o+c]);K(o,a);for(let c=0;c<3;c++)a[o+c]=encf(a[o+c])}}
  return{w:im.w,h:im.h,a}}
const GAM=[x=>x,enc,x=>x**(1/1.8),x=>x**(1/2.2)],DEG=[x=>x,dec,x=>x**1.8,x=>x**2.2]
function lookFn(l,amount){const{to,from}=lookSpace(l),g=table(GAM[l.gamma]||GAM[1]),d=table(DEG[l.gamma]||DEG[1]),N=l.n,t=l.lut,c=x=>x<0?0:x>1?1:x
  return(o,a)=>{const v=mv(to,[a[o],a[o+1],a[o+2]]),i=v.map(x=>at(g,x)*(N-1)),b=i.map(x=>Math.min(x|0,N-2)),f=i.map((x,k)=>x-b[k]),r=[0,0,0];for(let k=0;k<8;k++){const x=k>>2,y=k>>1&1,z=k&1,w=(x?f[0]:1-f[0])*(y?f[1]:1-f[1])*(z?f[2]:1-f[2]),q=3*(((b[0]+x)*N+b[1]+y)*N+b[2]+z);r[0]+=w*t[q];r[1]+=w*t[q+1];r[2]+=w*t[q+2]}
    // keep whatever lies outside the table's colour range when the table says "extend"
    const u=mv(from,v.map((x,k)=>{const h=i[k]/(N-1),y=at(d,c(h+amount*(r[k]-h)));return l.gamut?y+(x-c(x)):y}));a[o]=c(u[0]);a[o+1]=c(u[1]);a[o+2]=c(u[2])}}
export function toSpace(im,space){const n=im.w*im.h,o=new Uint8Array(n*3),M=XYZ2[space]?mul(XYZ2[space],PP2XYZ):null,g=space==='AdobeRGB'?table(x=>x**(1/2.2)):space==='sRGB'?null:table(x=>x**(1/1.8))
  for(let i=0;i<n*3;i+=3){let v=[at(DEC,im.a[i]),at(DEC,im.a[i+1]),at(DEC,im.a[i+2])];if(M)v=mv(M,v);for(let c=0;c<3;c++)o[i+c]=(g?at(g,v[c]):encf(Math.min(v[c],1)))*255+.5}return{w:im.w,h:im.h,a:o}}
/** Fold a whole-image mask's curves into the main channel curves, so older apps need no mask support. */
export function mergeCurves(s){const M=(s.MaskGroupBasedCorrections||[]);if(!M.length||!M.every(wholeImage)||M.some(m=>m.MainCurve))return s;const r={...s,MaskGroupBasedCorrections:[]},ch=channels(s);['Red','Green','Blue'].forEach((k,c)=>{const f=x=>ch[c].reduce((v,t)=>at(t,v),x/255)*255,p0=flat(s['ToneCurvePV2012'+k]||[0,0,255,255]),lo=p0[0],hi=p0[p0.length-2]
    let xs=[lo,hi];const fit=()=>curve(xs.flatMap(x=>[x,Math.round(f(x))]));while(xs.length<16){const t=fit();let e=0,b=0;for(let x=lo;x<=hi;x++){if(xs.includes(x))continue;const d=Math.abs(at(t,x/255)*255-f(x));if(d>e)[e,b]=[d,x]}if(e<.6)break;xs=[...xs,b].sort((a,b)=>a-b)}
    r['ToneCurvePV2012'+k]=xs.flatMap(x=>[x,Math.round(f(x))])});return r}
