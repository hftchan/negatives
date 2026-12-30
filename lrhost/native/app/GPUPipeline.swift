// Full Metal GPU Compute pipeline for Apple Silicon (A17 Pro):
// - Super-pixel GPU raw sensor shrink -> MTLTexture (also powers ~30ms <=2048px exports!)
// - Full-resolution Bayer (5x5 Malvar-He-Cutler) and X-Trans (1-pass & 3-pass Markesteijn with FP16 lab/drv + 3D fused dispatches + single command buffer)
// - Heterogeneous GPU/CPU support (tryDemosaicTexture lets Lane 2 run on 6-core CPU simultaneously while GPU runs Lane 1!)
// - Fused GPU Develop (area downsample or bilinear + camera matrix + 3D HSV + curves + 3D Film Look + color space + separable unsharp mask + rotate)
// - True hardware roofline microbenchmarks (non-foldable FP16/FP32 TFLOPS + Unified Memory GB/s)
import Metal
import Foundation

private let computeSource = """
#include <metal_stdlib>
using namespace metal;

/* ============================================================================
 * 1. RAW SENSOR CELL AVERAGING (SHRINK) -> rgba16Float MTLTexture
 * ============================================================================ */
struct ShrinkP {
  uint pitch, x0, y0, S, P, w, h, per;
  float cmax;
  uint cfa[36];
  uint blk[36];
};
kernel void raw_shrink_k(
  device const ushort *raw [[buffer(0)]],
  constant ShrinkP &p [[buffer(1)]],
  texture2d<half, access::write> dst [[texture(0)]],
  uint2 gid [[thread_position_in_grid]])
{
  if (gid.x >= p.w || gid.y >= p.h) return;
  uint Y = p.y0 + gid.y * p.S;
  uint X = p.x0 + gid.x * p.S;
  float acc[3] = {0.f, 0.f, 0.f};
  float cnt[3] = {0.f, 0.f, 0.f};
  float bt[3]  = {0.f, 0.f, 0.f};
  for (uint j = 0; j < p.S; j++) {
    uint yy = (Y + j) % p.P;
    uint rowOff = (Y + j) * p.pitch + X;
    for (uint k = 0; k < p.S; k++) {
      uint xx = (X + k) % p.P;
      uint idx = yy * 6 + xx;
      uint c = p.cfa[idx];
      acc[c] += float(raw[rowOff + k]);
      cnt[c] += 1.f;
      bt[c]  += float(p.blk[idx]);
    }
  }
  half3 rgb;
  for (int c = 0; c < 3; c++) {
    float denom = max(1.f, cnt[c] * p.cmax - bt[c]);
    float v = (acc[c] - bt[c]) / denom;
    rgb[c] = half(max(v, 6e-5f));
  }
  dst.write(half4(rgb, half(1.0h)), gid);
}

/* ============================================================================
 * 2. BAYER 5x5 MALVAR-HE-CUTLER GPU DEMOSAIC -> rgba16Unorm MTLTexture
 * ============================================================================ */
struct BayerP {
  int pitch, w, h;
  int cfa[4];
  float blk[4];
  float mul[3];
};
static inline float bayer_at(device const ushort *raw, constant BayerP &p, int y, int x) {
  int yy = y < 0 ? -y : (y >= p.h ? 2 * p.h - 2 - y : y);
  int xx = x < 0 ? -x : (x >= p.w ? 2 * p.w - 2 - x : x);
  yy = clamp(yy, 0, p.h - 1);
  xx = clamp(xx, 0, p.w - 1);
  int idx = ((yy & 1) << 1) | (xx & 1);
  int c = p.cfa[idx];
  return clamp((float(raw[uint(yy) * uint(p.pitch) + uint(xx)]) - p.blk[idx]) * p.mul[c], 0.f, 65535.f);
}
kernel void bayer_demosaic_k(
  device const ushort *raw [[buffer(0)]],
  constant BayerP &p [[buffer(1)]],
  texture2d<float, access::write> dst [[texture(0)]],
  uint2 gid [[thread_position_in_grid]])
{
  int x = int(gid.x), y = int(gid.y);
  if (x >= p.w || y >= p.h) return;
  int ry = y & 1, rx = x & 1;
  int c = p.cfa[(ry << 1) | rx];
  float p00   = bayer_at(raw, p, y, x);
  float pm10  = bayer_at(raw, p, y - 1, x);
  float pp10  = bayer_at(raw, p, y + 1, x);
  float p0m1  = bayer_at(raw, p, y, x - 1);
  float p0p1  = bayer_at(raw, p, y, x + 1);
  float pm20  = bayer_at(raw, p, y - 2, x);
  float pp20  = bayer_at(raw, p, y + 2, x);
  float p0m2  = bayer_at(raw, p, y, x - 2);
  float p0p2  = bayer_at(raw, p, y, x + 2);
  float pm1m1 = bayer_at(raw, p, y - 1, x - 1);
  float pm1p1 = bayer_at(raw, p, y - 1, x + 1);
  float pp1m1 = bayer_at(raw, p, y + 1, x - 1);
  float pp1p1 = bayer_at(raw, p, y + 1, x + 1);
  float R, G, B;
  if (c == 1) {
    G = p00;
    float hcol = (4.f * (p0m1 + p0p1) + 5.f * p00 - (p0m2 + p0p2 + pm1m1 + pm1p1 + pp1m1 + pp1p1) + 0.5f * (pm20 + pp20)) * 0.125f;
    float vcol = (4.f * (pm10 + pp10) + 5.f * p00 - (pm20 + pp20 + pm1m1 + pm1p1 + pp1m1 + pp1p1) + 0.5f * (p0m2 + p0p2)) * 0.125f;
    if (p.cfa[(ry << 1) | (rx ^ 1)] == 0) { R = hcol; B = vcol; } else { B = hcol; R = vcol; }
  } else {
    G = (2.f * (pm10 + pp10 + p0m1 + p0p1) + 4.f * p00 - (pm20 + pp20 + p0m2 + p0p2)) * 0.125f;
    float opp = (2.f * (pm1m1 + pm1p1 + pp1m1 + pp1p1) + 6.f * p00 - 1.5f * (pm20 + pp20 + p0m2 + p0p2)) * 0.125f;
    if (c == 0) { R = p00; B = opp; } else { B = p00; R = opp; }
  }
  dst.write(float4(clamp(R, 0.f, 65535.f) / 65535.f, clamp(G, 0.f, 65535.f) / 65535.f, clamp(B, 0.f, 65535.f) / 65535.f, 1.f), gid);
}

/* ============================================================================
 * 3. X-TRANS MARKESTEIJN (1-PASS & 3-PASS) GPU DEMOSAIC — THREADGROUP SRAM FUSED
 * Fuses Lab + directional slope in 1.9 KB on-chip SRAM (deletes 66 MB bLab buffer!),
 * uses 648 B / 400 B threadgroup tiles in homo & finish (9x-25x fewer DRAM reads),
 * and keeps stripH = 60 cache-resident in A17 Pro SLC with a single command buffer.
 * ============================================================================ */
struct XTP {
  int pitch, w, h;
  int sw, sh, y0, ch, edge, nd, sr, sc, planeOffset;
  int col[36];
  float black[36];
  float mul[3];
  float cam[9];
  int hex_dx[72];  // [3][3][8]
  int hex_dy[72];  // [3][3][8]
};
static inline int xt_within(int x, int n) {
  return x < 0 ? x + (5 - x) / 6 * 6 : (x >= n ? x - (x - n + 6) / 6 * 6 : x);
}
static inline int xt_lim(int x, int a, int b) { return x < a ? a : (x > b ? b : x); }
static inline int xt_clip(int x) { return xt_lim(x, 0, 65535); }
static inline int xt_hex(constant XTP &p, int r3, int c3, int k) {
  int idx = (r3 * 3 + c3) * 8 + k;
  return p.hex_dx[idx] + p.hex_dy[idx] * p.sw;
}

/* Camera-scanned film: 24x24 threadgroup-SRAM tiled 7x7 joint filter + 18x18 HaloGuard + radial corner adaptation
 * Uses the same gain, filter and clamp as nr_xfilm_adaptive in c/optics.c. */
struct XFP { int pitch, w, h; float mix, green; int textureMode; float black[36]; float gain[144]; };
kernel void xfilm_k(
  device const ushort *raw [[buffer(0)]],
  constant XFP &p [[buffer(1)]],
  constant packed_float3 *W [[buffer(2)]],
  texture2d<float, access::write> dst [[texture(0)]],
  uint2 tgp [[threadgroup_position_in_grid]],
  uint2 tid [[thread_position_in_threadgroup]])
{
  threadgroup float rawTile[24][24];
  threadgroup float3 aTile[18][18];
  int gx0 = int(tgp.x) * 16, gy0 = int(tgp.y) * 16;
  uint flat = tid.y * 16u + tid.x;

  // Phase 1: 256 threads cooperatively load 24x24 = 576 calibrated sensor values into on-chip SRAM
  for (uint idx = flat; idx < 576u; idx += 256u) {
    int ty = int(idx / 24u), tx = int(idx % 24u);
    int sy = xt_within(gy0 + ty - 4, p.h);
    int sx = xt_within(gx0 + tx - 4, p.w);
    int r6 = (sy % 6) * 6, r12 = (sy % 12) * 12;
    rawTile[ty][tx] = (float(raw[uint(sy) * uint(p.pitch) + uint(sx)]) - p.black[r6 + sx % 6]) * p.gain[r12 + sx % 12];
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // Phase 2: compute 18x18 = 324 unsharpened `a` values for 3x3 HaloGuard overshoot clamping
  for (uint idx = flat; idx < 324u; idx += 256u) {
    int ly = int(idx / 18u), lx = int(idx % 18u);
    int py = gy0 + ly - 1, px = gx0 + lx - 1;
    int y = clamp(py, 0, p.h - 1), x = clamp(px, 0, p.w - 1);
    int rx0 = (px < 0) ? (1 - gx0) : (px >= p.w ? (p.w - gx0) : lx);
    int ry0 = (py < 0) ? (1 - gy0) : (py >= p.h ? (p.h - gy0) : ly);
    constant packed_float3 *A = W + ((y % 6) * 6 + (x % 6)) * 49;
    float3 a = 0;
    for (int e = 0; e < 7; e++) {
      for (int d = 0; d < 7; d++) {
        a += rawTile[ry0 + e][rx0 + d] * float3(A[e * 7 + d]);
      }
    }
    aTile[ly][lx] = max(a, 0.f);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // Phase 3: 16x16 threads compute radially-adaptive sharpened output + 3x3 HaloGuard
  int x = gx0 + int(tid.x), y = gy0 + int(tid.y);
  if (x >= p.w || y >= p.h) return;
  int lx = int(tid.x), ly = int(tid.y);
  constant packed_float3 *A = W + ((y % 6) * 6 + (x % 6)) * 49;
  constant packed_float3 *B = A + 36 * 49;
  float3 a = 0, b = 0;
  for (int e = 0; e < 7; e++) {
    for (int d = 0; d < 7; d++) {
      float v = rawTile[ly + 1 + e][lx + 1 + d];
      a += v * float3(A[e * 7 + d]);
      b += v * float3(B[e * 7 + d]);
    }
  }
  float mix = p.mix;
  if (mix > 0.f) {
    float cx = 0.5f * float(p.w), cy = 0.5f * float(p.h);
    float invCx = 1.f / cx, invCy = 1.f / cy;
    float dx = (float(x) - cx) * invCx, dy = (float(y) - cy) * invCy;
    float r2 = min(0.5f * (dx * dx + dy * dy), 1.f);
    mix = min(1.f, mix * (1.00f + 0.35f * r2));
  }
  float d = b.g - a.g;
  float ag = max(a.g, 0.f);
  float invBright = 1.f / (1100.f * p.green);
  float l = ag * invBright;
  float low = mix * (0.2f + 0.5f * min(l, 1.f));
  float top = mix <= 0.7f ? mix * 1.42f : 0.994f + 0.02f * (mix - 0.7f);
  float much = low + (top - low) * (d * d) / (d * d + 4.f * p.green * ag + 300.f * p.green * p.green);
  if (p.textureMode != 0) {
    float edge = d*d / (d*d + 4.f*p.green*ag + 300.f*p.green*p.green + .0036f*ag*ag);
    much = .14f*p.mix + (mix-.14f*p.mix)*edge;
  }
  float3 u = max(a, 0.f);
  float3 lo3 = float3(1e9f), hi3 = float3(0.f);
  for (int j = 0; j <= 2; j++) {
    for (int k = 0; k <= 2; k++) {
      float3 nv = aTile[ly + j][lx + k];
      lo3 = min(lo3, nv);
      hi3 = max(hi3, nv);
    }
  }
  float3 margin = 0.18f * (hi3 - lo3) + 120.f * p.green;
  float3 lo = max(0.4f * u, lo3 - margin);
  float3 hi = min(2.5f * u, hi3 + margin);
  float3 bounded = clamp(u + much * (b - u), 0.4f * u, 2.5f * u);
  float3 guarded = clamp(bounded, lo, hi);
  float3 f = guarded + 0.125f * (bounded - guarded);
  dst.write(float4(min(f / 65535.f, 1.f), 0.f), uint2(x, y));
}

kernel void xt_load_k(
  device const ushort *raw [[buffer(0)]],
  constant XTP &p [[buffer(1)]],
  device ushort *v [[buffer(2)]],
  device ushort *planes [[buffer(3)]],
  uint2 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y);
  if (c >= p.sw || r >= p.sh) return;
  int sy = xt_within(p.y0 - p.edge + r, p.h);
  int sx = xt_within(c - p.edge, p.w);
  int r6 = r % 6, c6 = c % 6;
  int ci = p.col[r6 * 6 + c6];
  float f = (float(raw[uint(sy) * uint(p.pitch) + uint(sx)]) - p.black[r6 * 6 + c6]) * p.mul[ci];
  ushort val = ushort(int(clamp(f, 0.f, 65535.f)));
  uint stride = uint(p.sw) * uint(p.sh);
  uint i = uint(r) * uint(p.sw) + uint(c);
  v[i] = val;
  for (uint d = 0; d < 4; d++) {
    uint base = d * 3 * stride + i;
    planes[base] = val;
    planes[base + stride] = val;
    planes[base + 2 * stride] = val;
  }
}

kernel void xt_green_k(
  constant XTP &p [[buffer(0)]],
  device const ushort *v [[buffer(1)]],
  device ushort *lo_buf [[buffer(2)]],
  device ushort *hi_buf [[buffer(3)]],
  device ushort *planes [[buffer(4)]],
  uint2 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y);
  if (c < 6 || c >= p.sw - 6 || r < 6 || r >= p.sh - 6) return;
  int rr = (r + 3 - p.sr) % 3, cc = (c + 3 - p.sc) % 3;
  if ((rr == 0) == (cc == 0)) return;
  int flip = rr == 0 ? 1 : 0;
  int back = (rr == 0) ? (cc == 2 ? 1 : 0) : (rr == 2 ? p.sw : 0);
  int kr = (r - (back == p.sw ? 1 : 0)) % 3;
  int kc = (c - (back == 1 ? 1 : 0) + 3) % 3;
  int i = r * p.sw + c, j = i - back;
  int lo = 65535, hi = 0;
  for (int e = 0; e < 6; e++) {
    int g = int(v[j + xt_hex(p, kr, kc, e)]);
    lo = min(lo, g); hi = max(hi, g);
  }
  lo_buf[i] = ushort(lo); hi_buf[i] = ushort(hi);
  int r3 = r % 3, c3 = c % 3;
  int h0 = xt_hex(p, r3, c3, 0), h1 = xt_hex(p, r3, c3, 1), h2 = xt_hex(p, r3, c3, 2);
  int h3 = xt_hex(p, r3, c3, 3), h4 = xt_hex(p, r3, c3, 4), h5 = xt_hex(p, r3, c3, 5);
  int own = int(v[i]);
  ushort g0 = ushort(xt_lim((174 * (int(v[i + h1]) + int(v[i + h0])) - 46 * (int(v[i + 2 * h1]) + int(v[i + 2 * h0]))) >> 8, lo, hi));
  ushort g1 = ushort(xt_lim((223 * int(v[i + h3]) + 33 * int(v[i + h2]) + 92 * (own - int(v[i - h2]))) >> 8, lo, hi));
  ushort g2 = ushort(xt_lim((164 * int(v[i + h4]) + 92 * int(v[i - 2 * h4]) + 33 * (2 * own - int(v[i + 3 * h4]) - int(v[i - 3 * h4]))) >> 8, lo, hi));
  ushort g3 = ushort(xt_lim((164 * int(v[i + h5]) + 92 * int(v[i - 2 * h5]) + 33 * (2 * own - int(v[i + 3 * h5]) - int(v[i - 3 * h5]))) >> 8, lo, hi));
  uint stride = uint(p.sw) * uint(p.sh);
  planes[(uint(0 ^ flip) * 3 + 1) * stride + uint(i)] = g0;
  planes[(uint(1 ^ flip) * 3 + 1) * stride + uint(i)] = g1;
  planes[(uint(2 ^ flip) * 3 + 1) * stride + uint(i)] = g2;
  planes[(uint(3 ^ flip) * 3 + 1) * stride + uint(i)] = g3;
}

kernel void xt_spread_iso_k(
  constant XTP &p [[buffer(0)]],
  device ushort *planes [[buffer(1)]],
  uint2 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y);
  int a = 8;
  if (c < a || c >= p.sw - a || r < a || r >= p.sh - a) return;
  if ((r + 3 - p.sr) % 3 != 0 || (c + 3 - p.sc) % 3 != 0) return;
  uint stride = uint(p.sw) * uint(p.sh);
  int i0 = r * p.sw + c;
  int k = p.col[(r % 6) * 6 + ((c + 1) % 6)];
  int color[3][6];
  float diff[6] = {0, 0, 0, 0, 0, 0};
  int step = 1, pl = 0;
  for (int d = 0; d < 6; d++, step ^= (p.sw ^ 1), k ^= 2) {
    uint pbase = uint(p.planeOffset + pl) * 3 * stride;
    device ushort *G = planes + pbase + stride;
    for (int e = 0; e < 2; e++, k ^= 2) {
      device ushort *K = planes + pbase + uint(k) * stride;
      int s = step << e;
      int g = 2 * int(G[i0]) - int(G[i0 + s]) - int(G[i0 - s]);
      color[k][d] = g + int(K[i0 + s]) + int(K[i0 - s]);
      if (d > 1) {
        float q = float(int(G[i0 + s]) - int(G[i0 - s]) - int(K[i0 + s]) + int(K[i0 - s]));
        diff[d] += q * q + float(g) * float(g);
      }
    }
    if (d > 1 && (d & 1) && diff[d - 1] < diff[d]) {
      color[0][d] = color[0][d - 1];
      color[2][d] = color[2][d - 1];
    }
    if (d < 2 || (d & 1)) {
      planes[pbase + uint(i0)] = ushort(xt_clip(color[0][d] / 2));
      planes[pbase + 2 * stride + uint(i0)] = ushort(xt_clip(color[2][d] / 2));
      pl++;
    }
  }
}

kernel void xt_spread_rb_k(
  constant XTP &p [[buffer(0)]],
  device ushort *planes [[buffer(1)]],
  uint3 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y), d = int(gid.z);
  int a = 9;
  if (d >= 4 || c < a || c >= p.sw - a || r < a || r >= p.sh - a) return;
  int f = 2 - p.col[(r % 6) * 6 + (c % 6)];
  if (f == 1) return;
  int up = ((r + 3 - p.sr) % 3) != 0 ? 1 : 0;
  int s = up ? p.sw : 1;
  int t = up ? 3 : 3 * p.sw;
  int sure = (d > 1 || ((d ^ (up ? 0 : 1)) & 1)) ? 1 : 0;
  uint stride = uint(p.sw) * uint(p.sh);
  uint pbase = uint(p.planeOffset + d) * 3 * stride;
  device const ushort *G = planes + pbase + stride;
  device ushort *F = planes + pbase + uint(f) * stride;
  int i = r * p.sw + c;
  int g = int(G[i]), e = s;
  if (!sure && (abs(g - int(G[i + s])) + abs(g - int(G[i - s])) >= 2 * (abs(g - int(G[i + t])) + abs(g - int(G[i - t]))))) e = t;
  F[i] = ushort(xt_clip((int(F[i + e]) + int(F[i - e]) + 2 * g - int(G[i + e]) - int(G[i - e])) / 2));
}

kernel void xt_spread_gsq_k(
  constant XTP &p [[buffer(0)]],
  device ushort *planes [[buffer(1)]],
  uint3 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y), d = int(gid.z);
  int a = 8;
  if (d >= 4 || c < a || c >= p.sw - a || r < a || r >= p.sh - a) return;
  if ((r + 3 - p.sr) % 3 == 0 || (c + 3 - p.sc) % 3 == 0) return;
  int r3 = r % 3, c3 = c % 3;
  int idxA = (r3 * 3 + c3) * 8 + 2 * d;
  int idxB = idxA + 1;
  int A = p.hex_dx[idxA] + p.hex_dy[idxA] * p.sw;
  int B = p.hex_dx[idxB] + p.hex_dy[idxB] * p.sw;
  bool asym = (p.hex_dx[idxA] + p.hex_dx[idxB] != 0) || (p.hex_dy[idxA] + p.hex_dy[idxB] != 0);
  uint stride = uint(p.sw) * uint(p.sh);
  uint pbase = uint(p.planeOffset + d) * 3 * stride;
  device const ushort *G = planes + pbase + stride;
  int i = r * p.sw + c;
  for (int e = 0; e < 4; e += 2) {
    device ushort *F = planes + pbase + uint(e) * stride;
    if (asym) F[i] = ushort(xt_clip((3 * int(G[i]) - 2 * int(G[i + A]) - int(G[i + B]) + 2 * int(F[i + A]) + int(F[i + B])) / 3));
    else      F[i] = ushort(xt_clip((2 * int(G[i]) - int(G[i + A]) - int(G[i + B]) + int(F[i + A]) + int(F[i + B])) / 2));
  }
}

kernel void xt_pass2_copy_k(
  constant XTP &p [[buffer(0)]],
  device ushort *planes [[buffer(1)]],
  uint gid [[thread_position_in_grid]])
{
  uint total = 12u * uint(p.sw) * uint(p.sh);
  if (gid >= total) return;
  planes[total + gid] = planes[gid];
}

kernel void xt_pass2_g_k(
  constant XTP &p [[buffer(0)]],
  device const ushort *lo_buf [[buffer(1)]],
  device const ushort *hi_buf [[buffer(2)]],
  device ushort *planes [[buffer(3)]],
  uint2 gid [[thread_position_in_grid]])
{
  int c = int(gid.x), r = int(gid.y);
  int a = 8;
  if (c < a || c >= p.sw - a || r < a || r >= p.sh - a) return;
  int f = p.col[(r % 6) * 6 + (c % 6)];
  if (f == 1) return;
  int flip = ((r + 3 - p.sr) % 3 == 0) ? 1 : 0;
  int i = r * p.sw + c;
  int lo = int(lo_buf[i]), hi = int(hi_buf[i]);
  int r3 = r % 3, c3 = c % 3;
  uint stride = uint(p.sw) * uint(p.sh);
  for (int d = 3; d < 6; d++) {
    int e = xt_hex(p, r3, c3, d);
    uint dirIdx = uint(4 + ((d - 2) ^ flip));
    uint pbase = dirIdx * 3 * stride;
    device ushort *G = planes + pbase + stride;
    device const ushort *F = planes + pbase + uint(f) * stride;
    G[i] = ushort(xt_lim((int(G[i - 2 * e]) + 2 * int(G[i + e]) - int(F[i - 2 * e]) - 2 * int(F[i + e]) + 3 * int(F[i])) / 3, lo, hi));
  }
}

static inline float lab_cbrt_fast(float r) {
  return r > 0.008856f ? powr(r, 1.f / 3.f) : (7.787f * r + 16.f / 116.f);
}

/* Fused Lab + Directional Slope in 18x18 threadgroup SRAM (1.9 KB): ZERO bLab DRAM reads/writes! */
kernel void xt_lab_slope_tg_k(
  constant XTP &p [[buffer(0)]],
  device const ushort *planes [[buffer(1)]],
  device half *drv [[buffer(2)]],
  uint3 tgid [[threadgroup_position_in_grid]],
  uint3 tid [[thread_position_in_threadgroup]])
{
  threadgroup half tL[324];
  threadgroup half tA[324];
  threadgroup half tB[324];
  int b = p.edge - 3;
  int d = int(tgid.z);
  if (d >= p.nd) return;
  int c0 = b + int(tgid.x) * 16;
  int r0 = b + int(tgid.y) * 16;
  uint stride = uint(p.sw) * uint(p.sh);
  uint pbase = uint(d) * 3u * stride;
  uint lid = tid.y * 16u + tid.x;
  for (uint idx = lid; idx < 324u; idx += 256u) {
    int ty = int(idx / 18u), tx = int(idx % 18u);
    int cc = clamp(c0 - 1 + tx, 0, p.sw - 1);
    int rr = clamp(r0 - 1 + ty, 0, p.sh - 1);
    uint i = uint(rr) * uint(p.sw) + uint(cc);
    float R = float(planes[pbase + i]);
    float G = float(planes[pbase + stride + i]);
    float B = float(planes[pbase + 2u * stride + i]);
    float x0 = clamp(0.5f + p.cam[0] * R + p.cam[1] * G + p.cam[2] * B, 0.f, 65535.f) * (1.f / 65535.f);
    float x1 = clamp(0.5f + p.cam[3] * R + p.cam[4] * G + p.cam[5] * B, 0.f, 65535.f) * (1.f / 65535.f);
    float x2 = clamp(0.5f + p.cam[6] * R + p.cam[7] * G + p.cam[8] * B, 0.f, 65535.f) * (1.f / 65535.f);
    float f0 = lab_cbrt_fast(x0), f1 = lab_cbrt_fast(x1), f2 = lab_cbrt_fast(x2);
    tL[idx] = half(116.f * f1 - 16.f);
    tA[idx] = half(500.f * (f0 - f1));
    tB[idx] = half(200.f * (f1 - f2));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  int c = c0 + int(tid.x), r = r0 + int(tid.y);
  if (c >= p.sw - b || r >= p.sh - b) return;
  int steps[4] = {1, 18, 19, 17};
  int f = steps[d & 3];
  int ti = (int(tid.y) + 1) * 18 + (int(tid.x) + 1);
  float g  = 2.f * float(tL[ti]) - float(tL[ti + f]) - float(tL[ti - f]);
  float a  = 2.f * float(tA[ti]) - float(tA[ti + f]) - float(tA[ti - f]) + g * (500.f / 232.f);
  float bb = 2.f * float(tB[ti]) - float(tB[ti + f]) - float(tB[ti - f]) - g * (500.f / 580.f);
  drv[uint(d) * stride + uint(r) * uint(p.sw) + uint(c)] = half(sqrt(g * g + a * a + bb * bb));
}

kernel void xt_homo_k(
  constant XTP &p [[buffer(0)]],
  device const half *drv [[buffer(1)]],
  device uchar *homo [[buffer(2)]],
  uint2 tgid [[threadgroup_position_in_grid]],
  uint2 tid [[thread_position_in_threadgroup]])
{
  threadgroup half dTile[324];
  int b = p.edge - 2;
  int c0 = b + int(tgid.x) * 16;
  int r0 = b + int(tgid.y) * 16;
  int c = c0 + int(tid.x), r = r0 + int(tid.y);
  bool valid = (c < p.sw - b && r < p.sh - b);
  uint stride = uint(p.sw) * uint(p.sh);
  uint i = valid ? (uint(r) * uint(p.sw) + uint(c)) : 0u;
  half thresh = half(0.0f);
  if (valid) {
    half least = drv[i];
    for (int d = 1; d < p.nd; d++) least = min(least, drv[uint(d) * stride + i]);
    thresh = least * half(2.828427h);
  }
  uint lid = tid.y * 16u + tid.x;
  int ti = (int(tid.y) + 1) * 18 + (int(tid.x) + 1);
  for (int d = 0; d < p.nd; d++) {
    device const half *dd = drv + uint(d) * stride;
    for (uint idx = lid; idx < 324u; idx += 256u) {
      int ty = int(idx / 18u), tx = int(idx % 18u);
      int cc = clamp(c0 - 1 + tx, 0, p.sw - 1);
      int rr = clamp(r0 - 1 + ty, 0, p.sh - 1);
      dTile[idx] = dd[uint(rr) * uint(p.sw) + uint(cc)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (valid) {
      uint s = 0;
      for (int dy = -1; dy <= 1; dy++) {
        int row = ti + dy * 18;
        s += uint(dTile[row - 1] <= thresh) + uint(dTile[row] <= thresh) + uint(dTile[row + 1] <= thresh);
      }
      homo[uint(d) * stride + i] = uchar(s);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
}

kernel void xt_finish_k(
  constant XTP &p [[buffer(0)]],
  device const ushort *planes [[buffer(1)]],
  device const uchar *homo [[buffer(2)]],
  texture2d<float, access::write> dst [[texture(0)]],
  uint2 tgid [[threadgroup_position_in_grid]],
  uint2 tid [[thread_position_in_threadgroup]])
{
  threadgroup uchar hTile[400];
  int x0 = int(tgid.x) * 16;
  int y0 = int(tgid.y) * 16;
  int x = x0 + int(tid.x), y = y0 + int(tid.y);
  bool valid = (x < p.w && y < p.ch);
  int c0 = x0 + p.edge, r0 = y0 + p.edge;
  uint stride = uint(p.sw) * uint(p.sh);
  uint lid = tid.y * 16u + tid.x;
  int ti = (int(tid.y) + 2) * 20 + (int(tid.x) + 2);
  uchar sum[8];
  for (int d = 0; d < p.nd; d++) {
    device const uchar *hm = homo + uint(d) * stride;
    for (uint idx = lid; idx < 400u; idx += 256u) {
      int ty = int(idx / 20u), tx = int(idx % 20u);
      int cc = clamp(c0 - 2 + tx, 0, p.sw - 1);
      int rr = clamp(r0 - 2 + ty, 0, p.sh - 1);
      hTile[idx] = hm[uint(rr) * uint(p.sw) + uint(cc)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (valid) {
      uint s = 0;
      for (int dy = -2; dy <= 2; dy++) {
        int row = ti + dy * 20;
        s += uint(hTile[row - 2]) + uint(hTile[row - 1]) + uint(hTile[row]) + uint(hTile[row + 1]) + uint(hTile[row + 2]);
      }
      sum[d] = uchar(s);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  if (!valid) return;
  if (p.nd == 8) {
    for (int d = 0; d < 4; d++) {
      uchar e = sum[d], f = sum[d + 4];
      sum[d] = e < f ? 0 : e;
      sum[d + 4] = e > f ? 0 : f;
    }
  }
  uchar top = sum[0];
  for (int d = 1; d < p.nd; d++) top = max(top, sum[d]);
  top = uchar(int(top) - (int(top) >> 3));
  uint i = uint(y + p.edge) * uint(p.sw) + uint(x + p.edge);
  float a0 = 0, a1 = 0, a2 = 0, cnt = 0;
  for (int d = 0; d < p.nd; d++) {
    if (sum[d] >= top) {
      uint pbase = uint(d) * 3u * stride + i;
      a0 += float(planes[pbase]);
      a1 += float(planes[pbase + stride]);
      a2 += float(planes[pbase + 2u * stride]);
      cnt += 1.f;
    }
  }
  float inv = 1.f / (cnt * 65535.f);
  dst.write(float4(a0 * inv, a1 * inv, a2 * inv, 1.f), uint2(uint(x), uint(p.y0 + y)));
}

/* ============================================================================
 * 4. FUSED GPU FULL-RESOLUTION DEVELOP + AREA DOWNSAMPLE / BILINEAR + SHARPEN + ROTATE
 * Exact mathematical match to c/render.c (nr_develop).
 * ============================================================================ */
struct DevP {
  float n0, n1, n2, e;
  float M[9];
  float spM[9];
  float to[9];
  float from[9];
  float texScale[3];
  float amount, sat, sharpen;
  float g[4];
  int hasHSV, srgbHSV, H, S, V;
  int hasCurve, hasMain, hasLUT, lutN, lutGamma, lutGamut;
  int hasSpM, spCurve;
  int cropX, cropY, cropW, cropH;
  int uw, uh, outW, outH, rot, bits, stride;
};
static inline float3 dE(float3 x) { return select(1.055f * powr(max(x, 1e-9f), 1.f / 2.4f) - 0.055f, 12.92f * x, x <= 0.0031308f); }
static inline float3 dL(float3 x) { return select(powr((x + 0.055f) / 1.055f, 2.4f), x / 12.92f, x <= 0.04045f); }
static inline float dT(constant float *t, int k, float x) {
  x = clamp(x, 0.f, 1.f) * 4096.f;
  int i = int(x);
  constant float *a = t + k * 4098;
  return a[i] + (a[i + 1] - a[i]) * (x - float(i));
}
static inline float3 dtone(constant float *t, int k, float3 c) {
  float a = max3(c.r, c.g, c.b), b = min3(c.r, c.g, c.b), d = a - b;
  float fa = dT(t, k, a), fb = dT(t, k, b);
  return fb + (c - b) * (d > 1e-7f ? (fa - fb) / d : 0.f);
}
static inline float3 dE_romm(float3 x) { return select(powr(max(x, 1e-9f), 1.f / 1.8f), 16.f * max(x, 0.f), x < (1.f / 512.f)); }
static inline float3 dL_romm(float3 x) { return select(powr(max(x, 1e-9f), 1.8f), max(x, 0.f) * (1.f / 16.f), x < (16.f / 512.f)); }
static inline float3 dge(float3 x, int g) { return g == 0 ? x : (g == 2 ? dE_romm(x) : (g == 3 ? powr(max(x, 0.f), 1.f / 2.2f) : dE(x))); }
static inline float3 dgd(float3 x, int g) { return g == 0 ? x : (g == 2 ? dL_romm(x) : (g == 3 ? powr(max(x, 0.f), 2.2f) : dL(x))); }
static inline float3 dm3(constant float *m, float3 v) {
  return float3(m[0]*v.x + m[1]*v.y + m[2]*v.z, m[3]*v.x + m[4]*v.y + m[5]*v.z, m[6]*v.x + m[7]*v.y + m[8]*v.z);
}

kernel void dev_color_k(
  texture2d<float, access::sample> src [[texture(0)]],
  texture3d<float, access::sample> hsv [[texture(1)]],
  texture3d<float, access::sample> lut [[texture(2)]],
  texture2d<float, access::write> work [[texture(3)]],
  constant DevP &p [[buffer(0)]],
  constant float *t [[buffer(1)]],
  uint2 gid [[thread_position_in_grid]])
{
  int x = int(gid.x), y = int(gid.y);
  if (x >= p.uw || y >= p.uh) return;
  float3 rawc;
  if (p.uw == p.cropW && p.uh == p.cropH) {
    rawc = src.read(uint2(uint(p.cropX + x), uint(p.cropY + y))).rgb;
  } else if (p.uw > p.cropW || p.uh > p.cropH) {
    // Hardware bilinear when matching super-pixel grid to e.g. 2048px (within 2.5%)
    constexpr sampler bs(filter::linear, address::clamp_to_edge);
    float u = (float(p.cropX) + (float(x) + 0.5f) * (float(p.cropW) / float(p.uw))) / float(src.get_width());
    float v = (float(p.cropY) + (float(y) + 0.5f) * (float(p.cropH) / float(p.uh))) / float(src.get_height());
    rawc = src.sample(bs, float2(u, v)).rgb;
  } else {
    float fy = float(p.cropH) / float(p.uh), fx = float(p.cropW) / float(p.uw);
    float y0 = float(y) * fy, y1 = y0 + fy;
    float x0 = float(x) * fx, x1 = x0 + fx;
    float3 acc = float3(0.f);
    float wsum = 0.f;
    for (int j = int(y0); j < p.cropH && float(j) < y1; j++) {
      float wy = min(float(j + 1), y1) - max(float(j), y0);
      if (wy <= 0.f) continue;
      float3 rowa = float3(0.f);
      float rw = 0.f;
      for (int k = int(x0); k < p.cropW && float(k) < x1; k++) {
        float wx = min(float(k + 1), x1) - max(float(k), x0);
        if (wx <= 0.f) continue;
        rowa += wx * src.read(uint2(uint(p.cropX + k), uint(p.cropY + j))).rgb;
        rw += wx;
      }
      acc += wy * rowa;
      wsum += wy * rw;
    }
    rawc = acc / max(wsum, 1e-6f);
  }
  rawc *= float3(p.texScale[0], p.texScale[1], p.texScale[2]);
  float3 c = clamp(dm3(p.M, min(rawc, float3(p.n0, p.n1, p.n2))) * p.e, 0.f, 1.f);
  constexpr sampler hs(filter::linear, s_address::clamp_to_edge, t_address::repeat, r_address::clamp_to_edge);
  constexpr sampler ls(filter::linear, address::clamp_to_edge);
  if (p.sat >= 0.f && p.sat != 1.f) { // before any curve, as in render.c
    float3 y3 = float3(0.28804f, 0.711874f, 0.000086f);
    float yv = dot(c, y3);
    c = max(yv + clamp(p.sat * (c - yv), y3 - 1.f, 1.f - y3), 0.f);
  }
  if (p.hasHSV) {
    float X = max3(c.r, c.g, c.b), d = X - min3(c.r, c.g, c.b);
    float h = d > 0.f ? (X == c.r ? (c.g - c.b) / d : (X == c.g ? 2.f + (c.b - c.r) / d : 4.f + (c.r - c.g) / d)) : 0.f;
    if (h < 0.f) h += 6.f;
    float S = X > 0.f ? d / X : 0.f;
    float v = p.srgbHSV ? dE(float3(X)).r : X;
    float3 D = float3(float(p.S), float(p.H), float(p.V));
    float3 q = hsv.sample(hs, float3((S * (D.x - 1.f) + 0.5f) / D.x, h / 6.f + 0.5f / D.y, (v * (D.z - 1.f) + 0.5f) / D.z)).rgb;
    h = fmod(h + q.r / 60.f + 6.f, 6.f);
    S = clamp(S * q.g, 0.f, 1.f);
    v = clamp(v * q.b, 0.f, 1.f);
    if (p.srgbHSV) v = dL(float3(v)).r;
    float3 k = clamp(abs(fmod(h + float3(0.f, 4.f, 2.f), 6.f) - 3.f) - 1.f, 0.f, 1.f);
    c = v * mix(float3(1.f), k, S);
  }
  if (p.hasCurve) c = dtone(t, 0, c);
  c = dE(c);
  if (p.hasMain) c = dtone(t, 1, c);
  c = float3(dT(t, 2, c.r), dT(t, 3, c.g), dT(t, 4, c.b));
  if (p.sat < 0.f) c = dE(float3(dot(dL(c), float3(0.28804f, 0.711874f, 0.000086f)))); // black and white
  if (p.hasLUT) {
    float N = float(p.lutN);
    float3 v = dm3(p.to, dL(c)), q = clamp(v, 0.f, 1.f);
    float3 i = dge(q, p.lutGamma);
    float3 r = lut.sample(ls, (i.bgr * (N - 1.f) + 0.5f) / N).rgb;
    float3 yv = dgd(clamp(i + p.amount * (r - i), 0.f, 1.f), p.lutGamma);
    c = dE(clamp(dm3(p.from, yv + float(p.lutGamut) * (v - q)), 0.f, 1.f));
  }
  float3 lin = dL(c);
  float3 sp = p.hasSpM ? dm3(p.spM, lin) : lin;
  sp = clamp(sp, 0.f, 1.f);
  if (p.spCurve == 0) sp = dE(sp);
  else if (p.spCurve == 1) sp = powr(sp, 1.f / 2.2f);
  else sp = dE_romm(sp);
  float lum = 0.25f * sp.r + 0.60f * sp.g + 0.15f * sp.b;
  work.write(float4(sp, lum), gid);
}

kernel void dev_sharp_h_k(
  texture2d<float, access::read> work [[texture(0)]],
  texture2d<float, access::write> blurH [[texture(1)]],
  constant DevP &p [[buffer(0)]],
  uint2 gid [[thread_position_in_grid]])
{
  int x = int(gid.x), y = int(gid.y);
  if (x >= p.uw || y >= p.uh) return;
  float s = p.g[0] * work.read(gid).a;
  for (int e = 1; e <= 3; e++) {
    int xl = max(0, x - e), xr = min(p.uw - 1, x + e);
    s += p.g[e] * (work.read(uint2(uint(xl), uint(y))).a + work.read(uint2(uint(xr), uint(y))).a);
  }
  blurH.write(float4(s, 0.f, 0.f, 0.f), gid);
}

static inline uint2 dev_rot_pos(int x, int y, constant DevP &p) {
  switch (p.rot & 3) {
    case 1: return uint2(uint(p.uh - 1 - y), uint(x));
    case 2: return uint2(uint(p.uw - 1 - x), uint(p.uh - 1 - y));
    case 3: return uint2(uint(y), uint(p.uw - 1 - x));
    default: return uint2(uint(x), uint(y));
  }
}

kernel void dev_out_buf_k(
  texture2d<float, access::read> work [[texture(0)]],
  texture2d<float, access::read> blurH [[texture(1)]],
  constant DevP &p [[buffer(0)]],
  device uchar *out8 [[buffer(1)]],
  device ushort *out16 [[buffer(2)]],
  uint2 gid [[thread_position_in_grid]])
{
  int x = int(gid.x), y = int(gid.y);
  if (x >= p.uw || y >= p.uh) return;
  float4 wv = work.read(gid);
  float3 rgb = wv.rgb;
  if (p.sharpen > 0.f) {
    float s = p.g[0] * blurH.read(gid).r;
    for (int e = 1; e <= 3; e++) {
      int yu = max(0, y - e), yd = min(p.uh - 1, y + e);
      s += p.g[e] * (blurH.read(uint2(uint(x), uint(yu))).r + blurH.read(uint2(uint(x), uint(yd))).r);
    }
    float q = p.sharpen * clamp(wv.a - s, -0.12f, 0.12f);
    rgb = clamp(rgb + q, 0.f, 1.f);
  }
  uint2 dp = dev_rot_pos(x, y, p);
  size_t idx = (size_t(dp.y) * size_t(p.outW) + size_t(dp.x)) * size_t(p.stride);
  if (p.bits == 8) {
    out8[idx]     = uchar(rgb.r * 255.f + 0.5f);
    out8[idx + 1] = uchar(rgb.g * 255.f + 0.5f);
    out8[idx + 2] = uchar(rgb.b * 255.f + 0.5f);
    if (p.stride == 4) out8[idx + 3] = 255;
  } else {
    out16[idx]     = ushort(rgb.r * 65535.f + 0.5f);
    out16[idx + 1] = ushort(rgb.g * 65535.f + 0.5f);
    out16[idx + 2] = ushort(rgb.b * 65535.f + 0.5f);
    if (p.stride == 4) out16[idx + 3] = 65535;
  }
}

kernel void dev_out_tex_k(
  texture2d<float, access::read> work [[texture(0)]],
  texture2d<float, access::read> blurH [[texture(1)]],
  texture2d<float, access::write> dst [[texture(2)]],
  constant DevP &p [[buffer(0)]],
  uint2 gid [[thread_position_in_grid]])
{
  int x = int(gid.x), y = int(gid.y);
  if (x >= p.uw || y >= p.uh) return;
  float4 wv = work.read(gid);
  float3 rgb = wv.rgb;
  if (p.sharpen > 0.f) {
    float s = p.g[0] * blurH.read(gid).r;
    for (int e = 1; e <= 3; e++) {
      int yu = max(0, y - e), yd = min(p.uh - 1, y + e);
      s += p.g[e] * (blurH.read(uint2(uint(x), uint(yu))).r + blurH.read(uint2(uint(x), uint(yd))).r);
    }
    float q = p.sharpen * clamp(wv.a - s, -0.12f, 0.12f);
    rgb = clamp(rgb + q, 0.f, 1.f);
  }
  dst.write(float4(rgb, 1.f), dev_rot_pos(x, y, p));
}

/* ============================================================================
 * 5. TRUE NON-FOLDABLE HARDWARE ROOFLINE MICROBENCHMARKS (FP16, FP32, UMA BW)
 * ============================================================================ */
kernel void bench_fp16_k(device const half4 *seed [[buffer(0)]], device half4 *out [[buffer(1)]], constant int &iters [[buffer(2)]], uint gid [[thread_position_in_grid]]) {
  half4 a = seed[gid & 63];
  half4 b = seed[(gid + 1) & 63];
  half4 c = seed[(gid + 2) & 63];
  half4 d = seed[(gid + 3) & 63];
  for (int i = 0; i < iters; i++) {
    a = fma(a, b, c); b = fma(b, c, d); c = fma(c, d, a); d = fma(d, a, b);
    a = fma(a, b, c); b = fma(b, c, d); c = fma(c, d, a); d = fma(d, a, b);
  }
  out[gid] = a + b + c + d;
}

kernel void bench_fp32_k(device const float4 *seed [[buffer(0)]], device float4 *out [[buffer(1)]], constant int &iters [[buffer(2)]], uint gid [[thread_position_in_grid]]) {
  float4 a = seed[gid & 63];
  float4 b = seed[(gid + 1) & 63];
  float4 c = seed[(gid + 2) & 63];
  float4 d = seed[(gid + 3) & 63];
  for (int i = 0; i < iters; i++) {
    a = fma(a, b, c); b = fma(b, c, d); c = fma(c, d, a); d = fma(d, a, b);
    a = fma(a, b, c); b = fma(b, c, d); c = fma(c, d, a); d = fma(d, a, b);
  }
  out[gid] = a + b + c + d;
}

kernel void bench_bw_k(device const float4 *src [[buffer(0)]], device float4 *dst [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
  uint i = gid * 4u;
  dst[i] = src[i]; dst[i + 1u] = src[i + 1u]; dst[i + 2u] = src[i + 2u]; dst[i + 3u] = src[i + 3u];
}
"""

private struct ShrinkParams {
  var pitch: UInt32 = 0, x0: UInt32 = 0, y0: UInt32 = 0, S: UInt32 = 0, P: UInt32 = 0, w: UInt32 = 0, h: UInt32 = 0, per: UInt32 = 0
  var cmax: Float = 65535
  var cfa: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
  var blk: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

private struct BayerParams {
  var pitch: Int32 = 0, w: Int32 = 0, h: Int32 = 0
  var cfa: (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
  var blk: (Float, Float, Float, Float) = (0, 0, 0, 0)
  var mul: (Float, Float, Float) = (1, 1, 1)
}

private struct XFParams {
  var pitch: Int32 = 0, w: Int32 = 0, h: Int32 = 0, mix: Float = 0, green: Float = 1, textureMode: Int32 = 0
}

private struct XTParams {
  var pitch: Int32 = 0, w: Int32 = 0, h: Int32 = 0
  var sw: Int32 = 0, sh: Int32 = 0, y0: Int32 = 0, ch: Int32 = 0, edge: Int32 = 0, nd: Int32 = 4, sr: Int32 = 0, sc: Int32 = 0, planeOffset: Int32 = 0
  var col: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
  var black: (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
  var mul: (Float, Float, Float) = (1, 1, 1)
  var cam: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1,0,0,0,1,0,0,0,1)
  var hex_dx: (Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
  var hex_dy: (Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32,Int32) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

private struct DevParams {
  var n0: Float = 1, n1: Float = 1, n2: Float = 1, e: Float = 1
  var M: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1,0,0,0,1,0,0,0,1)
  var spM: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1,0,0,0,1,0,0,0,1)
  var to: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1,0,0,0,1,0,0,0,1)
  var from: (Float, Float, Float, Float, Float, Float, Float, Float, Float) = (1,0,0,0,1,0,0,0,1)
  var texScale: (Float, Float, Float) = (1, 1, 1)
  var amount: Float = 1, sat: Float = 1, sharpen: Float = 0
  var g: (Float, Float, Float, Float) = (1, 0, 0, 0)
  var hasHSV: Int32 = 0, srgbHSV: Int32 = 0, H: Int32 = 0, S: Int32 = 0, V: Int32 = 0
  var hasCurve: Int32 = 0, hasMain: Int32 = 0, hasLUT: Int32 = 0, lutN: Int32 = 0, lutGamma: Int32 = 0, lutGamut: Int32 = 0
  var hasSpM: Int32 = 0, spCurve: Int32 = 0
  var cropX: Int32 = 0, cropY: Int32 = 0, cropW: Int32 = 0, cropH: Int32 = 0
  var uw: Int32 = 0, uh: Int32 = 0, outW: Int32 = 0, outH: Int32 = 0, rot: Int32 = 0, bits: Int32 = 8, stride: Int32 = 4
}

final class GPUPipeline {
  static var initError: String?
  static let shared = GPUPipeline()
  let dev: MTLDevice, queue: MTLCommandQueue
  private let pShrink, pBayer: MTLComputePipelineState
  private let pXFilm, pXtLoad, pXtGreen, pXtIso, pXtRB, pXtGsq, pXtP2Copy, pXtP2G, pXtLabSlope, pXtHomo, pXtFin: MTLComputePipelineState
  private let pDevColor, pDevSharpH, pDevOutBuf, pDevOutTex: MTLComputePipelineState
  private let pBenchFP16, pBenchFP32, pBenchBW: MTLComputePipelineState
  private let demosaicLock = NSLock()

  private init?() {
    guard let g = GPU.shared else { return nil }
    let d = g.dev
    dev = d; queue = g.queue
    do {
      let lib = try d.makeLibrary(source: computeSource, options: nil)
      func mk(_ name: String) throws -> MTLComputePipelineState {
        guard let fn = lib.makeFunction(name: name) else { throw Fail("missing Metal kernel " + name) }
        return try d.makeComputePipelineState(function: fn)
      }
      pShrink = try mk("raw_shrink_k"); pBayer = try mk("bayer_demosaic_k")
      pXFilm = try mk("xfilm_k"); pXtLoad = try mk("xt_load_k"); pXtGreen = try mk("xt_green_k"); pXtIso = try mk("xt_spread_iso_k")
      pXtRB = try mk("xt_spread_rb_k"); pXtGsq = try mk("xt_spread_gsq_k"); pXtP2Copy = try mk("xt_pass2_copy_k")
      pXtP2G = try mk("xt_pass2_g_k"); pXtLabSlope = try mk("xt_lab_slope_tg_k")
      pXtHomo = try mk("xt_homo_k"); pXtFin = try mk("xt_finish_k")
      pDevColor = try mk("dev_color_k"); pDevSharpH = try mk("dev_sharp_h_k")
      pDevOutBuf = try mk("dev_out_buf_k"); pDevOutTex = try mk("dev_out_tex_k")
      pBenchFP16 = try mk("bench_fp16_k"); pBenchFP32 = try mk("bench_fp32_k"); pBenchBW = try mk("bench_bw_k")
      // These use groups of 16 x 16. A graphics chip that allows fewer leaves the work to the processor.
      for p in [pXFilm, pXtLabSlope, pXtHomo, pXtFin] where p.maxTotalThreadsPerThreadgroup < 256 || p.staticThreadgroupMemoryLength > d.maxThreadgroupMemoryLength { throw Fail("threadgroups too small") }
    } catch { GPUPipeline.initError = "\(error)"; NSLog("Negatives GPUPipeline: \(error)"); return nil }
  }

  /// Copy sensor data into a shared Metal buffer (~0.9ms on 51 GB/s LPDDR5; 100% safe on both iPhone and Simulator).
  private func sensorBuffer(_ s: NRSensor) -> (MTLBuffer, Int)? {
    // raw already includes both margins. Only the visible columns of the last
    // row are guaranteed to exist when there is no bottom padding.
    guard let rawPtr = s.raw, let needed = sensorByteCount(s) else { return nil }
    guard let b = dev.makeBuffer(bytes: rawPtr, length: needed, options: .storageModeShared) else { return nil }
    return (b, 0)
  }

  private func dispatch2D(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ w: Int, _ h: Int) {
    guard w > 0, h > 0 else { return }
    e.setComputePipelineState(p)
    let tw = min(16, p.threadExecutionWidth)
    let th = min(16, max(1, p.maxTotalThreadsPerThreadgroup / tw))
    e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
  }

  private func dispatch3D(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ w: Int, _ h: Int, _ d: Int) {
    guard w > 0, h > 0, d > 0 else { return }
    e.setComputePipelineState(p)
    let tw = min(16, p.threadExecutionWidth)
    let th = min(8, max(1, p.maxTotalThreadsPerThreadgroup / tw))
    e.dispatchThreads(MTLSize(width: w, height: h, depth: d), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
  }

  private func dispatchTG16(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ w: Int, _ h: Int, _ d: Int = 1) {
    guard w > 0, h > 0, d > 0 else { return }
    e.setComputePipelineState(p)
    e.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: d), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
  }

  private func copyCFA(_ s: NRSensor) -> ([Int32], [UInt32]) {
    var col = [Int32](repeating: 0, count: 36), blk = [UInt32](repeating: 0, count: 36)
    withUnsafeBytes(of: s.cfa) { raw in for i in 0..<36 { col[i] = Int32(raw[i]) } }
    withUnsafeBytes(of: s.black) { raw in let u = raw.bindMemory(to: UInt32.self); for i in 0..<36 { blk[i] = u[i] } }
    return (col, blk)
  }

  /// Average sensor cells for the intermediate screen preview only.
  func shrinkTexture(_ s: NRSensor, crop customCrop: [Int]? = nil, maxLong: Int, mipmapped: Bool = true) -> MTLTexture? {
    let cr = customCrop ?? [Int(s.crop.0), Int(s.crop.1), Int(s.crop.2), Int(s.crop.3)]
    let P = Int(s.period), cell = P == 6 ? 3 : 2
    let x0 = (cr[0] + cell - 1) / cell * cell, y0 = (cr[1] + cell - 1) / cell * cell
    var n = 1; let L = max(cr[2], cr[3])
    // Never overshrink below target maxLong (keeps 24MP Bayer at crisp 3000px & 40MP X-Trans at 2576px!)
    while L / (cell * (n + 1)) >= maxLong { n += 1 }
    let S = cell * n, w = (cr[0] + cr[2] - x0) / S, h = (cr[1] + cr[3] - y0) / S
    guard w > 0, h > 0, let (buf, off) = sensorBuffer(s) else { return nil }
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: mipmapped)
    desc.usage = [.shaderWrite, .shaderRead]; desc.storageMode = .private
    guard let tex = dev.makeTexture(descriptor: desc), let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
    var sp = ShrinkParams()
    sp.pitch = UInt32(s.pitch); sp.x0 = UInt32(x0); sp.y0 = UInt32(y0); sp.S = UInt32(S); sp.P = UInt32(P)
    sp.w = UInt32(w); sp.h = UInt32(h); sp.per = UInt32(S % P == 0 ? 1 : P / cell); sp.cmax = Float(s.white)
    let (col, blk) = copyCFA(s)
    withUnsafeMutableBytes(of: &sp.cfa) { dst in let p = dst.bindMemory(to: UInt32.self); for i in 0..<36 { p[i] = UInt32(col[i]) } }
    withUnsafeMutableBytes(of: &sp.blk) { dst in let p = dst.bindMemory(to: UInt32.self); for i in 0..<36 { p[i] = blk[i] } }
    enc.setBuffer(buf, offset: off, index: 0)
    enc.setBytes(&sp, length: MemoryLayout<ShrinkParams>.size, index: 1)
    enc.setTexture(tex, index: 0)
    dispatch2D(enc, pShrink, w, h)
    enc.endEncoding()
    if mipmapped, tex.mipmapLevelCount > 1 { guard let blit = cmd.makeBlitCommandEncoder() else { return nil }; blit.generateMipmaps(for: tex); blit.endEncoding() }
    cmd.commit(); cmd.waitUntilCompleted()
    guard cmd.status == .completed else { return nil }
    return tex
  }

  /// Upload CPU-demosaiced uint16 RGBA buffer (from nr_raw_full) to an .rgba16Unorm MTLTexture (~2ms on 51 GB/s UMA)
  func uploadDemosaiced(_ px: UnsafePointer<UInt16>, w: Int, h: Int, scale: [Float], mipmapped: Bool = false) -> (tex: MTLTexture, scale: SIMD3<Float>)? {
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: w, height: h, mipmapped: mipmapped)
    desc.usage = [.shaderRead]; desc.storageMode = .shared
    guard let tex = dev.makeTexture(descriptor: desc) else { return nil }
    tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 8)
    if mipmapped && tex.mipmapLevelCount > 1 {
      guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return nil }
      blit.generateMipmaps(for: tex); blit.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
      guard cmd.status == .completed else { return nil }
    }
    return (tex, SIMD3<Float>(scale[0] * 65535.0, scale[1] * 65535.0, scale[2] * 65535.0))
  }

  /// Non-blocking GPU demosaic attempt for heterogeneous CPU+GPU batch scheduling:
  /// returns nil immediately if another lane is already using the GPU demosaic engine so caller can run CPU nr_raw_full in parallel!
  func tryDemosaicTexture(_ s: NRSensor, quality: Int32, mipmapped: Bool = false) -> (tex: MTLTexture, scale: SIMD3<Float>)? {
    guard demosaicLock.try() else { return nil }
    defer { demosaicLock.unlock() }
    return demosaicLocked(s, quality: quality, mipmapped: mipmapped)
  }

  /// Full-resolution GPU Demosaic (both X-Trans Markesteijn 1/3-pass AND Bayer Malvar-He-Cutler) -> rgba16Unorm MTLTexture + texScale
  func demosaicTexture(_ s: NRSensor, quality: Int32, mipmapped: Bool = false) -> (tex: MTLTexture, scale: SIMD3<Float>)? {
    demosaicLock.lock(); defer { demosaicLock.unlock() }
    return demosaicLocked(s, quality: quality, mipmapped: mipmapped)
  }

  private func demosaicLocked(_ s: NRSensor, quality: Int32, mipmapped: Bool) -> (tex: MTLTexture, scale: SIMD3<Float>)? {
    let w = Int(s.w), h = Int(s.h)
    guard w >= 48, h >= 48, let (rawBuf, rawOff) = sensorBuffer(s) else { return nil }
    let scale = SIMD3<Float>(s.scale.0 * 65535.0, s.scale.1 * 65535.0, s.scale.2 * 65535.0)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: w, height: h, mipmapped: mipmapped)
    desc.usage = [.shaderWrite, .shaderRead]; desc.storageMode = .private
    guard let outTex = dev.makeTexture(descriptor: desc) else { return nil }

    if s.period == 2 {
      let (col, blk) = copyCFA(s)
      var cnt = [0, 0, 0, 0]; for v in [col[0], col[1], col[6], col[7]] { cnt[Int(v & 3)] += 1 }
      guard cnt[0] == 1, cnt[1] == 2, cnt[2] == 1 else { return nil }
      var bp = BayerParams()
      bp.pitch = s.pitch; bp.w = s.w; bp.h = s.h
      bp.cfa = (col[0], col[1], col[6], col[7])
      bp.blk = (Float(blk[0]), Float(blk[1]), Float(blk[6]), Float(blk[7]))
      bp.mul = (s.mul.0, s.mul.1, s.mul.2)
      guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
      enc.setBuffer(rawBuf, offset: rawOff, index: 0)
      enc.setBytes(&bp, length: MemoryLayout<BayerParams>.size, index: 1)
      enc.setTexture(outTex, index: 0)
      dispatch2D(enc, pBayer, w, h)
      enc.endEncoding()
      if mipmapped, outTex.mipmapLevelCount > 1 { guard let blit = cmd.makeBlitCommandEncoder() else { return nil }; blit.generateMipmaps(for: outTex); blit.endEncoding() }
      cmd.commit(); cmd.waitUntilCompleted()
      guard cmd.status == .completed else { return nil }
      return (outTex, scale)
    }

    guard s.period == 6 else { return nil }
    let film = quality & (NR_TEXTURE - 1)
    if film >= NR_FILM {
      var weights = [Float](repeating: 0, count: 10584), gain = [Float](repeating: 0, count: 144), sensor = s
      if nr_xfilm_setup(&sensor, &weights, &gain) != 0 {
        // faulty pixels, as in c/xfilm.c. The buffer is our own copy
        var at = [Int32](repeating: 0, count: Int(NR_HOT))
        var good = [UInt16](repeating: 0, count: Int(NR_HOT))
        let faulty = Int(nr_hot(&sensor, &at, &good, NR_HOT))
        let cells = rawBuf.contents().advanced(by: rawOff).assumingMemoryBound(to: UInt16.self)
        for i in 0..<faulty {
          let pos = Int(at[i])
          cells[pos / w * Int(s.pitch) + pos % w] = good[i]
        }
        let head = XFParams(pitch: s.pitch, w: s.w, h: s.h, mix: Float(film - NR_FILM) / 100, green: s.mul.1, textureMode: quality & NR_TEXTURE)
        var bytes = withUnsafeBytes(of: head) { Data($0) }
        // Explicit Float($0): [UInt32].map(Float.init) resolves to Float.init(bitPattern: UInt32)!
        for x in copyCFA(s).1.map({ Float($0) }) + gain { withUnsafeBytes(of: x) { bytes.append(contentsOf: $0) } }
        guard let wBuf = dev.makeBuffer(bytes: weights, length: weights.count * 4, options: .storageModeShared), let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        enc.setBuffer(rawBuf, offset: rawOff, index: 0)
        bytes.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 1) }
        enc.setBuffer(wBuf, offset: 0, index: 2)
        enc.setTexture(outTex, index: 0)
        dispatchTG16(enc, pXFilm, w, h)
        enc.endEncoding()
        if mipmapped, outTex.mipmapLevelCount > 1 { guard let blit = cmd.makeBlitCommandEncoder() else { return nil }; blit.generateMipmaps(for: outTex); blit.endEncoding() }
        cmd.commit(); cmd.waitUntilCompleted()
        return cmd.status == .completed ? (outTex, scale) : nil
      }
    }
    let best = quality >= 1
    let (col, blk) = copyCFA(s)
    var counts = [0, 0, 0, 0]; for v in col { counts[Int(v & 3)] += 1 }
    guard counts[0] == 8, counts[1] == 20, counts[2] == 8 else { return nil }
    func colAt(_ r: Int, _ c: Int) -> Int32 { col[((r + 6) % 6) * 6 + ((c + 6) % 6)] }
    let orth = [1, 0, 0, 1, -1, 0, 0, -1, 1, 0, 0, 1]
    let patt = [[0, 1, 0, -1, 2, 0, -1, 0, 1, 1, 1, -1, 0, 0, 0, 0], [0, 1, 0, -2, 1, 0, -2, 0, 1, 1, -2, -2, 1, -1, -1, 1]]
    var sr = -1, sc = -1
    var hdx = [Int32](repeating: 0, count: 72), hdy = [Int32](repeating: 0, count: 72)
    for r in 0..<3 { for c in 0..<3 { var ng = 0; for d in stride(from: 0, to: 10, by: 2) {
      let g = colAt(r, c) == 1 ? 1 : 0
      if colAt(r + orth[d], c + orth[d + 2]) == 1 { ng = 0 } else { ng += 1 }
      if ng == 4 { sr = r; sc = c }
      if ng == g + 1 { for k in 0..<8 {
        let v = orth[d] * patt[g][k * 2] + orth[d + 1] * patt[g][k * 2 + 1]
        let q = orth[d + 2] * patt[g][k * 2] + orth[d + 3] * patt[g][k * 2 + 1]
        let slot = (r * 3 + c) * 8 + (k ^ ((g * 2) & d))
        hdx[slot] = Int32(q); hdy[slot] = Int32(v)
      } } } } }
    guard sr >= 0 else { return nil }
    for r in 0..<6 { for c in 0..<6 { if (col[r * 6 + c] != 1) != (((r + 3 - sr) % 3 == 0) != ((c + 3 - sc) % 3 == 0)) { return nil } } }

    let passes = best ? 3 : 1
    let nd = passes > 1 ? 8 : 4
    let m = passes > 1 ? 18 : 12
    let edge = m + 6
    let stripH = 60 // cache-resident in A17 Pro SLC with bLab eliminated!
    let sw = w + 2 * edge, maxSh = stripH + 2 * edge
    let maxStride = sw * maxSh
    guard
      let bV = dev.makeBuffer(length: maxStride * 2, options: .storageModePrivate),
      let bLo = dev.makeBuffer(length: maxStride * 2, options: .storageModePrivate),
      let bHi = dev.makeBuffer(length: maxStride * 2, options: .storageModePrivate),
      let bPlanes = dev.makeBuffer(length: nd * 3 * maxStride * 2, options: .storageModePrivate),
      let bDrv = dev.makeBuffer(length: nd * maxStride * 2, options: .storageModePrivate),     // FP16 half!
      let bHomo = dev.makeBuffer(length: nd * maxStride, options: .storageModePrivate)
    else { return nil }

    var baseP = XTParams()
    baseP.pitch = s.pitch; baseP.w = s.w; baseP.h = s.h
    baseP.sw = Int32(sw); baseP.edge = Int32(edge); baseP.nd = Int32(nd); baseP.sr = Int32(sr); baseP.sc = Int32(sc)
    baseP.mul = (s.mul.0, s.mul.1, s.mul.2)
    baseP.cam = (s.cam.0.0, s.cam.0.1, s.cam.0.2, s.cam.1.0, s.cam.1.1, s.cam.1.2, s.cam.2.0, s.cam.2.1, s.cam.2.2)
    withUnsafeMutableBytes(of: &baseP.col) { dst in let p = dst.bindMemory(to: Int32.self); for i in 0..<36 { p[i] = col[i] } }
    withUnsafeMutableBytes(of: &baseP.black) { dst in let p = dst.bindMemory(to: Float.self); for i in 0..<36 { p[i] = Float(blk[i]) } }
    withUnsafeMutableBytes(of: &baseP.hex_dx) { dst in let p = dst.bindMemory(to: Int32.self); for i in 0..<72 { p[i] = hdx[i] } }
    withUnsafeMutableBytes(of: &baseP.hex_dy) { dst in let p = dst.bindMemory(to: Int32.self); for i in 0..<72 { p[i] = hdy[i] } }

    // Single command buffer across all strips (zero mid-image CPU/GPU stalls!)
    let totalStrips = (h + stripH - 1) / stripH
    guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
    for idx in 0..<totalStrips {
      let y0 = idx * stripH
      let ch = min(stripH, h - y0)
      let sh = ch + 2 * edge
      var p = baseP; p.y0 = Int32(y0); p.ch = Int32(ch); p.sh = Int32(sh); p.planeOffset = 0
      // 1. Load sensor & init 4 planes
      enc.setBuffer(rawBuf, offset: rawOff, index: 0)
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 1)
      enc.setBuffer(bV, offset: 0, index: 2)
      enc.setBuffer(bPlanes, offset: 0, index: 3)
      dispatch2D(enc, pXtLoad, sw, sh)
      // 2. Green at R/B in 4 dirs
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
      enc.setBuffer(bV, offset: 0, index: 1)
      enc.setBuffer(bLo, offset: 0, index: 2)
      enc.setBuffer(bHi, offset: 0, index: 3)
      enc.setBuffer(bPlanes, offset: 0, index: 4)
      dispatch2D(enc, pXtGreen, sw, sh)
      // 3. Spread R/B into planes 0..3
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
      enc.setBuffer(bPlanes, offset: 0, index: 1)
      dispatch2D(enc, pXtIso, sw, sh)
      dispatch3D(enc, pXtRB, sw, sh, 4)
      dispatch3D(enc, pXtGsq, sw, sh, 4)
      // 4. Optional passes 2 & 3 (planes 4..7)
      if passes > 1 {
        let total12 = 12 * sw * sh
        enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
        enc.setBuffer(bPlanes, offset: 0, index: 1)
        enc.setComputePipelineState(pXtP2Copy)
        enc.dispatchThreads(MTLSize(width: total12, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: min(256, pXtP2Copy.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        var p2 = p; p2.planeOffset = 4
        for _ in 1..<passes {
          enc.setBytes(&p2, length: MemoryLayout<XTParams>.size, index: 0)
          enc.setBuffer(bLo, offset: 0, index: 1)
          enc.setBuffer(bHi, offset: 0, index: 2)
          enc.setBuffer(bPlanes, offset: 0, index: 3)
          dispatch2D(enc, pXtP2G, sw, sh)
          enc.setBytes(&p2, length: MemoryLayout<XTParams>.size, index: 0)
          enc.setBuffer(bPlanes, offset: 0, index: 1)
          dispatch2D(enc, pXtIso, sw, sh)
          dispatch3D(enc, pXtRB, sw, sh, 4)
          dispatch3D(enc, pXtGsq, sw, sh, 4)
        }
      }
      // 5. Fused 3D CIELab + directional slope in 1.9 KB threadgroup SRAM (zero bLab buffer!)
      let slpW = sw - 2 * (edge - 3), slpH = sh - 2 * (edge - 3)
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
      enc.setBuffer(bPlanes, offset: 0, index: 1)
      enc.setBuffer(bDrv, offset: 0, index: 2)
      dispatchTG16(enc, pXtLabSlope, slpW, slpH, nd)
      // 6. Homogeneity 3x3 count in 648 B threadgroup SRAM
      let homW = sw - 2 * (edge - 2), homH = sh - 2 * (edge - 2)
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
      enc.setBuffer(bDrv, offset: 0, index: 1)
      enc.setBuffer(bHomo, offset: 0, index: 2)
      dispatchTG16(enc, pXtHomo, homW, homH)
      // 7. 5x5 sum in 400 B threadgroup SRAM + best direction average -> outTex
      enc.setBytes(&p, length: MemoryLayout<XTParams>.size, index: 0)
      enc.setBuffer(bPlanes, offset: 0, index: 1)
      enc.setBuffer(bHomo, offset: 0, index: 2)
      enc.setTexture(outTex, index: 0)
      dispatchTG16(enc, pXtFin, w, ch)
    }
    enc.endEncoding()
    if mipmapped, outTex.mipmapLevelCount > 1 { guard let blit = cmd.makeBlitCommandEncoder() else { return nil };
      blit.generateMipmaps(for: outTex); blit.endEncoding()
    }
    cmd.commit(); cmd.waitUntilCompleted()
    guard cmd.status == .completed else { return nil }
    return (outTex, scale)
  }

  /// Build DevParams + bind resources for full-resolution GPU develop
  private func makeDevParams(_ plan: Plan, _ texScale: SIMD3<Float>, crop: [Int], uw: Int, uh: Int, outW: Int, outH: Int, rot: Int, space: Space, bits: Int, stride: Int, sharpen: Double) -> DevParams {
    var dp = DevParams()
    func m9(_ a: [Double]) -> (Float, Float, Float, Float, Float, Float, Float, Float, Float) {
      let v = a.map(Float.init); return (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8])
    }
    dp.n0 = Float(plan.n[0]); dp.n1 = Float(plan.n[1]); dp.n2 = Float(plan.n[2]); dp.e = Float(plan.e)
    dp.M = m9(plan.M); dp.spM = m9(space.matrix); dp.to = m9(plan.to); dp.from = m9(plan.from)
    dp.texScale = (texScale.x, texScale.y, texScale.z)
    dp.amount = Float(plan.amount); dp.sat = Float(plan.sat); dp.sharpen = Float(sharpen)
    var g = [Float](repeating: 0, count: 4), gs = 0.0, sg = 0.85
    for e in 0...3 { g[e] = Float(exp(-Double(e * e) / (2 * sg * sg))); gs += (e > 0 ? 2.0 : 1.0) * Double(g[e]) }
    for e in 0...3 { g[e] /= Float(gs) }
    dp.g = (g[0], g[1], g[2], g[3])
    if plan.hsv != nil { dp.hasHSV = 1; dp.srgbHSV = plan.prof.srgb ? 1 : 0; dp.H = plan.prof.H; dp.S = plan.prof.S; dp.V = plan.prof.V }
    dp.hasCurve = plan.curve != nil ? 1 : 0; dp.hasMain = plan.main != nil ? 1 : 0
    if let l = plan.look { dp.hasLUT = 1; dp.lutN = Int32(l.n); dp.lutGamma = Int32(l.gamma); dp.lutGamut = Int32(l.gamut) }
    dp.hasSpM = space == .proPhoto ? 0 : 1; dp.spCurve = space.curve
    dp.cropX = Int32(crop[0]); dp.cropY = Int32(crop[1]); dp.cropW = Int32(crop[2]); dp.cropH = Int32(crop[3])
    dp.uw = Int32(uw); dp.uh = Int32(uh); dp.outW = Int32(outW); dp.outH = Int32(outH)
    dp.rot = Int32(rot); dp.bits = Int32(bits); dp.stride = Int32(stride)
    return dp
  }

  /// Develop a demosaiced/shrunk MTLTexture -> packed Data bitmap (3 or 4 channels, 8 or 16 bit)
  func developBitmap(tex: MTLTexture, texScale: SIMD3<Float>, plan: Plan, crop: [Int], targetSize: (Int, Int)? = nil, long: Int?, rot: Int, space: Space, bits: Int, channels: Int, sharpen: Double) -> Engine.Bitmap? {
    guard let g = GPU.shared else { return nil }
    let cw = crop[2], ch = crop[3]
    let (uw, uh): (Int, Int) = {
      if let ts = targetSize { return ts }
      let f = long.map { min(1.0, Double($0) / Double(max(cw, ch))) } ?? 1.0
      return (max(1, Int((Double(cw) * f).rounded())), max(1, Int((Double(ch) * f).rounded())))
    }()
    let outW = (rot & 1) == 1 ? uh : uw, outH = (rot & 1) == 1 ? uw : uh
    var dp = makeDevParams(plan, texScale, crop: crop, uw: uw, uh: uh, outW: outW, outH: outH, rot: rot, space: space, bits: bits, stride: channels, sharpen: sharpen)
    let workDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: bits > 8 ? .rgba32Float : .rgba16Float, width: uw, height: uh, mipmapped: false)
    workDesc.usage = [.shaderWrite, .shaderRead]; workDesc.storageMode = .private
    let blurDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: sharpen > 0 ? uw : 1, height: sharpen > 0 ? uh : 1, mipmapped: false)
    blurDesc.usage = [.shaderWrite, .shaderRead]; blurDesc.storageMode = .private
    let outBytes = outW * outH * channels * (bits / 8)
    guard
      let workTex = dev.makeTexture(descriptor: workDesc),
      let blurTex = dev.makeTexture(descriptor: blurDesc),
      let outBuf = dev.makeBuffer(length: max(16, outBytes), options: .storageModeShared),
      let dummyBuf = dev.makeBuffer(length: 16, options: .storageModeShared),
      let curveBuf = g.curveBuffer(plan),
      let cmd = queue.makeCommandBuffer(),
      let enc = cmd.makeComputeCommandEncoder()
    else { return nil }
    let (hsvTex, lutTex) = g.lutTextures(plan)
    enc.setTexture(tex, index: 0); enc.setTexture(hsvTex, index: 1); enc.setTexture(lutTex, index: 2); enc.setTexture(workTex, index: 3)
    enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
    enc.setBuffer(curveBuf, offset: 0, index: 1)
    dispatch2D(enc, pDevColor, uw, uh)
    if sharpen > 0 {
      enc.setTexture(workTex, index: 0); enc.setTexture(blurTex, index: 1)
      enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
      dispatch2D(enc, pDevSharpH, uw, uh)
    }
    enc.setTexture(workTex, index: 0); enc.setTexture(blurTex, index: 1)
    enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
    enc.setBuffer(bits == 8 ? outBuf : dummyBuf, offset: 0, index: 1)
    enc.setBuffer(bits == 16 ? outBuf : dummyBuf, offset: 0, index: 2)
    dispatch2D(enc, pDevOutBuf, uw, uh)
    enc.endEncoding()
    cmd.commit(); cmd.waitUntilCompleted()
    guard cmd.status == .completed else { return nil }
    // Zero-copy view backed directly by shared MTLBuffer (saves 96-122 MB alloc + memcpy on 24MP exports!)
    let data = Data(bytesNoCopy: outBuf.contents(), count: outBytes, deallocator: .custom { _, _ in withExtendedLifetime(outBuf) {} })
    return Engine.Bitmap(w: outW, h: outH, bits: bits, channels: channels, data: data)
  }

  /// Develop directly to an RGBA MTLTexture for zero-copy hardware CoreImage encoding (HEIC 10-bit / HEIC 8-bit)
  func developTexture(tex: MTLTexture, texScale: SIMD3<Float>, plan: Plan, crop: [Int], targetSize: (Int, Int)? = nil, long: Int?, rot: Int, space: Space, bits: Int, sharpen: Double) -> MTLTexture? {
    guard let g = GPU.shared else { return nil }
    let cw = crop[2], ch = crop[3]
    let (uw, uh): (Int, Int) = {
      if let ts = targetSize { return ts }
      let f = long.map { min(1.0, Double($0) / Double(max(cw, ch))) } ?? 1.0
      return (max(1, Int((Double(cw) * f).rounded())), max(1, Int((Double(ch) * f).rounded())))
    }()
    let outW = (rot & 1) == 1 ? uh : uw, outH = (rot & 1) == 1 ? uw : uh
    var dp = makeDevParams(plan, texScale, crop: crop, uw: uw, uh: uh, outW: outW, outH: outH, rot: rot, space: space, bits: bits, stride: 4, sharpen: sharpen)
    let workDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: bits > 8 ? .rgba32Float : .rgba16Float, width: uw, height: uh, mipmapped: false)
    workDesc.usage = [.shaderWrite, .shaderRead]; workDesc.storageMode = .private
    let blurDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: sharpen > 0 ? uw : 1, height: sharpen > 0 ? uh : 1, mipmapped: false)
    blurDesc.usage = [.shaderWrite, .shaderRead]; blurDesc.storageMode = .private
    let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: bits > 8 ? .rgba16Unorm : .rgba8Unorm, width: outW, height: outH, mipmapped: false)
    outDesc.usage = [.shaderWrite, .shaderRead]; outDesc.storageMode = .private
    guard
      let workTex = dev.makeTexture(descriptor: workDesc),
      let blurTex = dev.makeTexture(descriptor: blurDesc),
      let outTex = dev.makeTexture(descriptor: outDesc),
      let curveBuf = g.curveBuffer(plan),
      let cmd = queue.makeCommandBuffer(),
      let enc = cmd.makeComputeCommandEncoder()
    else { return nil }
    let (hsvTex, lutTex) = g.lutTextures(plan)
    enc.setTexture(tex, index: 0); enc.setTexture(hsvTex, index: 1); enc.setTexture(lutTex, index: 2); enc.setTexture(workTex, index: 3)
    enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
    enc.setBuffer(curveBuf, offset: 0, index: 1)
    dispatch2D(enc, pDevColor, uw, uh)
    if sharpen > 0 {
      enc.setTexture(workTex, index: 0); enc.setTexture(blurTex, index: 1)
      enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
      dispatch2D(enc, pDevSharpH, uw, uh)
    }
    enc.setTexture(workTex, index: 0); enc.setTexture(blurTex, index: 1); enc.setTexture(outTex, index: 2)
    enc.setBytes(&dp, length: MemoryLayout<DevParams>.size, index: 0)
    dispatch2D(enc, pDevOutTex, uw, uh)
    enc.endEncoding()
    cmd.commit(); cmd.waitUntilCompleted()
    guard cmd.status == .completed else { return nil }
    return outTex
  }

  /// True non-foldable Hardware Roofline Microbenchmark: returns (fp16TFLOPS, fp32TFLOPS, umaGBps)
  func benchmarkRoofline() -> (fp16TFLOPS: Double, fp32TFLOPS: Double, umaGBps: Double) {
    let threads = 1 << 18 // 262,144 threads
    var iters: Int32 = 512
    let flopsPerDispatch = Double(threads) * Double(iters) * 8.0 * 4.0 * 2.0
    var fp16TF = 0.0, fp32TF = 0.0, bwGBs = 0.0
    var seed32 = [Float](repeating: 0, count: 64 * 4)
    var seed16 = [Float16](repeating: 0, count: 64 * 4)
    for i in 0..<(64 * 4) {
      let v: Float = 0.999 + Float(i % 17) * 0.0001
      seed32[i] = v; seed16[i] = Float16(v)
    }
    if let s16 = dev.makeBuffer(bytes: seed16, length: seed16.count * 2, options: .storageModeShared),
       let s32 = dev.makeBuffer(bytes: seed32, length: seed32.count * 4, options: .storageModeShared),
       let buf = dev.makeBuffer(length: threads * 16, options: .storageModePrivate) {
      let tg = MTLSize(width: min(256, pBenchFP16.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
      let grid = MTLSize(width: threads, height: 1, depth: 1)
      // FP16 (4 dispatches = 34.4 GFLOPs)
      if let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() {
        enc.setComputePipelineState(pBenchFP16); enc.setBuffer(s16, offset: 0, index: 0); enc.setBuffer(buf, offset: 0, index: 1); enc.setBytes(&iters, length: 4, index: 2)
        let t0 = ms()
        for _ in 0..<4 { enc.dispatchThreads(grid, threadsPerThreadgroup: tg) }
        enc.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
        let sec = max(1e-5, (ms() - t0) / 1000.0)
        fp16TF = (flopsPerDispatch * 4.0) / sec / 1e12
      }
      // FP32 (4 dispatches = 34.4 GFLOPs)
      if let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() {
        enc.setComputePipelineState(pBenchFP32); enc.setBuffer(s32, offset: 0, index: 0); enc.setBuffer(buf, offset: 0, index: 1); enc.setBytes(&iters, length: 4, index: 2)
        let t0 = ms()
        for _ in 0..<4 { enc.dispatchThreads(grid, threadsPerThreadgroup: tg) }
        enc.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
        let sec = max(1e-5, (ms() - t0) / 1000.0)
        fp32TF = (flopsPerDispatch * 4.0) / sec / 1e12
      }
    }
    // Unified Memory Bandwidth (64 MB private read + 64 MB private write = 128 MB * 4 = 512 MB, 4x unrolled float4)
    let count = 4 * 1024 * 1024
    if let a = dev.makeBuffer(length: count * 16, options: .storageModePrivate),
       let b = dev.makeBuffer(length: count * 16, options: .storageModePrivate),
       let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() {
      enc.setComputePipelineState(pBenchBW); enc.setBuffer(a, offset: 0, index: 0); enc.setBuffer(b, offset: 0, index: 1)
      let tg = MTLSize(width: min(256, pBenchBW.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
      let grid = MTLSize(width: count / 4, height: 1, depth: 1)
      let t0 = ms()
      for _ in 0..<4 { enc.dispatchThreads(grid, threadsPerThreadgroup: tg) }
      enc.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
      let sec = max(1e-5, (ms() - t0) / 1000.0)
      bwGBs = (Double(count) * 16.0 * 2.0 * 4.0) / sec / 1e9
    }
    return (fp16TF, fp32TF, bwGBs)
  }
}
