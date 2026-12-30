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
// A corroborated small change must not save a different, spurious one.
static void mixed_boundaries(void) {
  enum { N=108 };
  static NFScan s[N];
  int r[N];
  for (int i=0;i<N;i++) {
    NFEdge *e=&s[i].edge;
    e->has[0]=e->sides=1;
    e->side[0][0]=.4f*powf(10,i<36?0:i<72?.006f:.013f);
    e->side[0][1]=e->rim[1]=.3f;
    e->side[0][2]=.15f;
    for (int j=0;j<NF_GRID;j++) {
      float v=.7f+.7f*j/NF_GRID;
      s[i].grid[3*j]=v*(i<36?.7f:1);
      s[i].grid[3*j+1]=s[i].grid[3*j+2]=v;
    }
  }
  assert(nf_rolls(s,NULL,N,r)==2);
  assert(r[35]==0 && r[36]==1 && r[107]==1);
}
// A short roll that starts with photos under street lamps, next to a longer roll of the same film. The lamps must stay in the light of those
// photos: the film curve of the short roll has to come out like that of its neighbour, or all its daylight photos turn teal.
static void lamps_are_not_film(void) {
  enum { N=80, SHORT=20, LAMPS=7 };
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
int main(void) {
  highlights(); noise(); bayer(); rolls(); mixed_boundaries(); lamps_are_not_film();
  puts("PASS Highlights, colour noise, grain, Bayer defects, roll boundaries, independent curves and street lamps");
}
