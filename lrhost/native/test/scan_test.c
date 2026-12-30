// Standalone checks of the develop controls. No private scans required.
#include "film.h"
#include "optics.h"
#include <assert.h>
#include <stdlib.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static void highlights(void) {
  NFPhoto p = {.axis={0,1,0,0,1,0},.range=1,.pivot=.5f,.model=4};
  for (p.bw=0;p.bw<2;p.bw++) for (p.look=0;p.look<NF_LOOKS;p.look++) {
    float prev[5]={0};
    for (int i=1;i<=480;i++) {
      float v=i/300.f, d[3]={v,v,v}, last=0;
      for (int j=0;j<5;j++) {
        float rgb[3]; p.highlights=(j-2)*.5f;
        nf_colour(&p,d,rgb);
        float y=.2126f*rgb[0]+.7152f*rgb[1]+.0722f*rgb[2];
        assert(isfinite(y) && y>=0 && y<=1.00001f);
        assert(y+1e-5f>=last && y+.0002f>=prev[j]);
        if (i==150 && j) assert(fabsf(last-y)<.002f);
        if (i==210 && j) assert(y>last+.005f);
        prev[j]=last=y;
      }
    }
  }
}

static void noise(void) {
  enum { W=64, H=32 };
  uint16_t in[W*H][4], out[W*H][4];
  for (int i=0;i<W*H;i++) {
    int t=i%W<W/2?4000:12000, n=(i%2)*240-120;
    in[i][0]=t+n; in[i][1]=t; in[i][2]=t-n; in[i][3]=7;
  }
  memcpy(out,in,sizeof out);
  assert(nr_denoise(*out,W,H,100,0));
  for (int i=W;i<W*(H-1);i++) {
    if (i%W==0 || i%W==W-1) continue;
    assert(abs((int)out[i][0]-out[i][2])<120);
    assert(abs((int)out[i][1]-in[i][1])<=1);
    assert(out[i][3]==7);
  }
  for (int i=0;i<W*H;i++) {
    int n=2000+(i%2)*120;
    in[i][0]=n*3; in[i][1]=n*2; in[i][2]=n;
  }
  memcpy(out,in,sizeof out);
  assert(nr_denoise(*out,W,H,0,85));
  for (int i=W+1;i<W*(H-1);i++) if (i%W>0 && i%W<W-1) {
    assert(abs((int)out[i][0]-3*out[i][2])<=2);
    assert(abs((int)out[i][2]-2060)<50);
  }
}

static void bayer(void) {
  uint16_t raw[32][37], value[8]; int at[8];
  NRSensor s={.raw=*raw,.period=2,.w=32,.pitch=37,.h=32,.white=16383};
  for (int y=0;y<32;y++) for (int x=0;x<37;x++) raw[y][x]=x<16?3000:9000;
  assert(!nr_bayer_hot(&s,at,value,8));
  raw[8][7]=16000; raw[16][23]=0;
  assert(nr_bayer_hot(&s,at,value,8)==2);
  assert(at[0]==8*32+7 && value[0]==3000 && at[1]==16*32+23 && value[1]==9000);
  assert(raw[8][7]==16000 && raw[16][23]==0);
  assert(nr_bayer_hot(&s,at,value,1)==1);
}

static void rolls(void) {
  enum { N=36 };
  static NFScan scans[N];
  NFPhoto prints[N]; int groups[N];
  for (int i=0;i<N;i++) {
    NFEdge *e=&scans[i].edge; e->has[0]=e->sides=1;
    for (int c=0;c<3;c++) {
      float v=c==0?.41f:c==1?.31f:.12f;
      if (i%2) v*=.5f; // shutter changes must not trigger splits
      e->side[0][c]=e->rim[c]=v;
      for (int j=0;j<NF_GRID;j++) scans[i].grid[j*3+c]=.1f+.001f*j-log10f(v)+.06f*sinf(j*.2f+c);
    }
  }
  assert(nf_film(scans,NULL,N,prints,groups)==1);
  for (int i=N/2;i<N;i++) {
    scans[i].edge.side[0][0]*=1.032f;
    for (int j=0;j<NF_GRID;j++) scans[i].grid[j*3]+=.0001f*j;
  }
  assert(nf_film(scans,NULL,N,prints,groups)==2);
  assert(groups[N/2-1]==0 && groups[N/2]==1);
  assert(memcmp(prints[0].axis,prints[N-1].axis,sizeof prints[0].axis));
}
// edge: how far red of the film edge moves, as a density. slope: how contrasty red is against green
static void roll_photo(NFScan *s, float edge, float slope) {
  NFEdge *e=&s->edge;
  e->has[0]=e->sides=1;
  e->side[0][0]=.4f*powf(10,edge); e->side[0][1]=e->rim[1]=.3f; e->side[0][2]=.15f;
  for (int j=0;j<NF_GRID;j++) {
    float v=.7f+.7f*j/NF_GRID;
    s->grid[3*j]=v*slope; s->grid[3*j+1]=s->grid[3*j+2]=v;
  }
}
static void mixed_boundaries(void) {
  enum { N=108 };
  static NFScan s[N];
  int r[N];
  // 108 photos do not fit on two rolls: the smaller change is a roll too
  for (int i=0;i<N;i++) roll_photo(s+i,i<36?0:i<72?.006f:.013f,i<36?.7f:1);
  assert(nf_rolls(s,NULL,N,r)==3);
  assert(r[35]==0 && r[36]==1 && r[71]==1 && r[72]==2);
  // the edge drifts a little half way through the second roll: still one roll
  for (int i=0;i<72;i++) roll_photo(s+i,i<36?0:i<54?.006f:.010f,i<36?.7f:1);
  assert(nf_rolls(s,NULL,72,r)==2);
  assert(r[35]==0 && r[36]==1 && r[71]==1);
}
// A long pause between scans is a hint, never proof: it settles a small change of the film edge, and cuts nothing where the film stays the same.
static void pauses(void) {
  enum { N=72 };
  static NFScan s[N]; static double when[N];
  int r[N];
  for (int k=0;k<3;k++) {
    for (int i=0;i<N;i++) { roll_photo(s+i,k==0&&i>=30?.0033f:0,1); when[i]=1000+9*i+(i>=30?300:0); }
    if (k==0) assert(nf_rolls(s,NULL,60,r)==nf_rolls_timed(s,NULL,NULL,60,r));
    if (k==0) { assert(nf_rolls_timed(s,NULL,when,60,r)==2 && r[29]==0 && r[30]==1); }
    if (k==1) assert(nf_rolls_timed(s,NULL,when,36,r)==1);
    if (k==2) { for (int i=0;i<N;i++) when[i]=i%5?0:1e9-i; assert(nf_rolls_timed(s,NULL,when,36,r)==1); } // unknown times, and clocks that run backwards
  }
}
// A short roll that starts with photos under street lamps, next to a longer roll of the same film. The lamps must stay in the light of those
// photos: the film curve of the short roll has to come out like that of its neighbour, or all its daylight photos turn teal.
static void lamps_are_not_film(void) {
  enum { N=60, SHORT=20, LAMPS=7 };
  static NFScan s[N];
  static NFPhoto p[N]; int roll[N];
  for (int i=0;i<N;i++) {
    NFEdge *e=&s[i].edge; e->has[0]=e->sides=1;
    float edge[3]={i<SHORT?.40f:.415f,.3f,.12f};
    for (int c=0;c<3;c++) e->side[0][c]=e->rim[c]=edge[c];
    for (int j=0;j<NF_GRID;j++) {
      // the same film everywhere: red and blue follow green along fixed curves
      float g=.12f+.85f*(float)((j*37+i*11)%NF_GRID)/NF_GRID, tone=.05f*sinf(j*.31f+i), blue=.05f*cosf(j*.17f+2*i);
      float d[3]={(g+tone)*.86f,g,(g+blue)*1.12f};
      if (i<LAMPS) { d[0]+=.10f; d[2]-=.16f; }
      for (int c=0;c<3;c++) s[i].grid[3*j+c]=d[c]-log10f(edge[c]);
    }
  }
  assert(nf_film(s,NULL,N,p,roll)==2 && roll[SHORT-1]==0 && roll[SHORT]==1);
  assert(p[0].model==p[N-1].model);
  for (float d=.2f;d<1.f;d+=.2f) for (int c=0;c<2;c++) {
    const float *a=p[0].axis+3*c, *b=p[N-1].axis+3*c;
    float x=a[0]+a[1]*d+a[2]*d*d, y=b[0]+b[1]*d+b[2]*d*d;
    assert(fabsf(x-y)<.03f);
  }
  assert(p[0].light[0]*p[0].light[1]<0 && fabsf(p[0].light[0]-p[SHORT-1].light[0])>.04f);
}
/* dust and hairs the user pointed at: gone, with real grain in their place and nothing else touched */
typedef struct { int n; } Kept;
static int keep(void *c, int x, int y, uint16_t was) { (void)x; (void)y; (void)was; ((Kept *)c)->n++; return 1; }
static int refuse(void *c, int x, int y, uint16_t was) { (void)c; (void)x; (void)y; (void)was; return 0; }
static float off_line(float x, float y, const float *m, float w, float h) {
  float ax=m[0]*w, ay=m[1]*h, dx=m[2]*w-ax, dy=m[3]*h-ay, l=dx*dx+dy*dy, t=l>0?((x-ax)*dx+(y-ay)*dy)/l:0;
  t=t<0?0:t>1?1:t; return hypotf(x-ax-t*dx,y-ay-t*dy);
}
static void marks(int period) {
  enum { W=900, P=916, H=600 };
  static const char xt[6][7]={"GBGGRG","RGRBGB","GBGGRG","GRGGBG","BGBRGR","GRGGBG"};
  static const float spot[3][5]={{.3f,.4f,.3f,.4f,.014f},{.5f,.3f,.75f,.62f,.008f},{.004f,.5f,.004f,.5f,.012f}};
  uint16_t *clean=malloc(P*H*2), *raw=malloc(P*H*2), *was=malloc(P*H*2);
  NRSensor s={.raw=raw,.period=period,.w=W,.h=H,.pitch=P,.white=16383,.crop={0,0,W,H}};
  for (int y=0;y<6;y++) for (int x=0;x<6;x++) {
    s.cfa[y][x]=period==2?(y%2?(x%2?2:1):(x%2?1:0)):xt[y][x]=='R'?0:xt[y][x]=='G'?1:2; s.black[y][x]=1000;
  }
  unsigned seed=7;
  for (int y=0;y<H;y++) for (int x=0;x<P;x++) {
    float g=0; for (int i=0;i<4;i++) { seed=seed*1664525u+1013904223u; g+=(float)(seed>>16)/65536.f-.5f; }
    static const float tone[3]={5200,3600,1500};
    float v=tone[s.cfa[y%6][x%6]]*expf(.0006f*(float)x-.0009f*(float)y+.05f*g);
    clean[y*P+x]=(uint16_t)(1000+v);
    float d=1; for (int i=0;i<3;i++) if (off_line((float)x+.5f,(float)y+.5f,spot[i],W,H)<spot[i][4]*W*.8f) d=.35f;
    raw[y*P+x]=(uint16_t)(1000+v*d);
  }
  memcpy(was,raw,P*H*2);
  char text[400]="1"; for (int i=0;i<3;i++) for (int k=0;k<5;k++) sprintf(text+strlen(text)," %.5f",spot[i][k]);
  Kept k={0};
  assert(nr_heal(&s,raw,text,keep,&k)==3 && k.n>1000);
  int changed=0;
  for (int i=0;i<3;i++) {
    double mean[3]={0}, sq=0, truth=0; int n[3]={0};
    for (int y=0;y<H;y++) for (int x=0;x<W;x++) if (off_line((float)x+.5f,(float)y+.5f,spot[i],W,H)<spot[i][4]*W) {
      double q=log((raw[y*P+x]-1000.)/(clean[y*P+x]-1000.)); int c=s.cfa[y%6][x%6];
      mean[c]+=q; n[c]++; if (c==1) { double e=log((raw[y*P+x]-1000.)/(3600*exp(.0006*x-.0009*y))), t=log((clean[y*P+x]-1000.)/(3600*exp(.0006*x-.0009*y))); sq+=e*e; truth+=t*t; }
    }
    for (int c=0;c<3;c++) assert(fabs(mean[c]/n[c])<.012);
    assert(sq>.7*truth && sq<1.4*truth); /* as grainy as the film around it */
  }
  for (int y=0;y<H;y++) for (int x=0;x<P;x++) if (raw[y*P+x]!=was[y*P+x]) {
    float f=1e9f; for (int i=0;i<3;i++) f=fminf(f,off_line((float)x+.5f,(float)y+.5f,spot[i],W,H)-spot[i][4]*W);
    assert(x<W && f<8.1f); changed++;
  }
  assert(changed==k.n);
  memcpy(raw,was,P*H*2);
  static const char *none[]={"","0","2 .5 .5 .5 .5 .01","1","1 .5 .5 .5","1 nan .5 .5 .5 .01","1 .5 .5 .5 .5 0","1 1.5 .5 .5 .5 .01","x"};
  for (unsigned i=0;i<sizeof none/sizeof *none;i++) assert(nr_heal(&s,raw,none[i],keep,&k)==0);
  assert(!memcmp(raw,was,P*H*2) && nr_heal(&s,raw,text,refuse,NULL)==-1 && !memcmp(raw,was,P*H*2));
  char *many=malloc(40*NR_MARKS*2); strcpy(many,"1"); for (int i=0;i<NR_MARKS+50;i++) strcat(many," .5 .5 .6 .6 .02");
  assert(nr_heal(&s,raw,many,keep,&k)>=0); /* too much and all on top of each other: no harm */
  free(many); free(clean); free(raw); free(was);
}

int main(void) {
  marks(6); marks(2);
  highlights(); noise(); bayer(); rolls(); mixed_boundaries(); pauses(); lamps_are_not_film();
  puts("PASS Highlights, colour noise, grain, Bayer defects, roll boundaries, independent curves, street lamps, and dust and hairs pointed at");
}
