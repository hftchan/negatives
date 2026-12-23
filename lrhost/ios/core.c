// Plain C and sockets, so the same code runs in the app and in the tests on Linux. See core.h.
#include "core.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <unistd.h>
#define P 1100
static char D[P], TOK[80], HOST[256], HPORT[8], SERVER[300], VER[40] = "none";
static int PORT, LS = -1;
static char *PK; static size_t PKN;
static pthread_mutex_t mq = PTHREAD_MUTEX_INITIALIZER, mf = PTHREAD_MUTEX_INITIALIZER, mr = PTHREAD_MUTEX_INITIALIZER, ml = PTHREAD_MUTEX_INITIALIZER;
typedef struct { char *p; size_t n; int code; char type[80]; } Buf;

static char *slurp(const char *f, size_t *n) { int d = open(f, O_RDONLY); struct stat s; if (d < 0) return 0; if (fstat(d, &s) || !S_ISREG(s.st_mode)) { close(d); return 0; }
  char *b = malloc(s.st_size + 1); size_t k = 0; ssize_t r; while (b && k < (size_t)s.st_size && (r = read(d, b + k, s.st_size - k)) > 0) k += r; close(d); if (!b) return 0; if (k != (size_t)s.st_size) { free(b); return 0; } b[k] = 0; if (n) *n = k; return b; }
static unsigned tmpn;
static void tmpname(char *t) { snprintf(t, P, "%s/tmp/%u", D, __sync_add_and_fetch(&tmpn, 1)); }
static int spit(const char *f, const char *b, size_t n) { char t[P]; tmpname(t); int d = open(t, O_WRONLY | O_CREAT | O_TRUNC, 0600); if (d < 0) return -1; size_t k = 0; ssize_t r; while (k < n && (r = write(d, b + k, n - k)) > 0) k += r; if (close(d) || k < n || rename(t, f)) { unlink(t); return -1; } return 0; }
static unsigned long long fnv(const char *s) { unsigned long long h = 1469598103934665603ULL; for (; *s; s++) h = (h ^ (unsigned char)*s) * 1099511628211ULL; return h; }
static void wipe(const char *p) { struct stat s; if (lstat(p, &s)) return; if (S_ISDIR(s.st_mode)) { DIR *d = opendir(p); struct dirent *e; char q[P]; if (d) { while ((e = readdir(d))) if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..") && snprintf(q, P, "%s/%s", p, e->d_name) < P) wipe(q); closedir(d); } rmdir(p); } else unlink(p); }

/* ---- the mini PC ---- */
static int dial(const char *h, const char *port, int ms) { struct addrinfo hint = {0}, *a = 0; hint.ai_socktype = SOCK_STREAM; if (getaddrinfo(h, port, &hint, &a)) return -1; int s = socket(a->ai_family, SOCK_STREAM, 0), e = 1; socklen_t l = sizeof e;
  if (s >= 0) { fcntl(s, F_SETFL, O_NONBLOCK); if (connect(s, a->ai_addr, a->ai_addrlen) && errno == EINPROGRESS) { struct pollfd p = {s, POLLOUT, 0}; if (poll(&p, 1, ms) == 1) getsockopt(s, SOL_SOCKET, SO_ERROR, &e, &l); } else e = errno == 0 ? 0 : e; if (e) { struct sockaddr_storage x; socklen_t n = sizeof x; if (!getpeername(s, (void *)&x, &n)) e = 0; } fcntl(s, F_SETFL, 0); if (e) { close(s); s = -1; } }
  freeaddrinfo(a); if (s >= 0) { struct timeval t = {25, 0}; setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t); setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
#ifdef SO_NOSIGPIPE
    int on = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
  } return s; }
static int sendall(int s, const char *b, size_t n) { while (n) { ssize_t r = send(s, b, n, 0); if (r <= 0) { if (r < 0 && errno == EINTR) continue; return -1; } b += r; n -= r; } return 0; }
static const char *hdr(const char *h, const char *name) { size_t n = strlen(name); for (const char *p = h; (p = strstr(p, "\r\n")); ) { p += 2; if (!strncasecmp(p, name, n) && p[n] == ':') { p += n + 1; while (*p == ' ') p++; return p; } } return 0; }
/** one request to the mini PC; code 0 when it could not be reached or the answer was cut short */
static Buf ask(const char *method, const char *path, const char *b, size_t n, int ms) { Buf r = {0}; char h[1500]; if (!HOST[0] || strlen(path) > 1000) return r; int s = dial(HOST, HPORT, ms); if (s < 0) return r;
  int k = snprintf(h, sizeof h, "%s %s HTTP/1.0\r\nHost: %s:%s\r\nContent-Length: %zu\r\n\r\n", method, path, HOST, HPORT, n); size_t cap = 65536, len = 0; char *a = 0;
  if (!sendall(s, h, k) && (!n || !sendall(s, b, n))) { a = malloc(cap + 1); ssize_t g; while (a && (g = recv(s, a + len, cap - len, 0)) > 0) { len += g; if (len == cap) { char *z = realloc(a, (cap *= 2) + 1); if (!z) { free(a); a = 0; } else a = z; } } }
  close(s); if (!a) return r; a[len] = 0; char *e = strstr(a, "\r\n\r\n"); if (!e || strncmp(a, "HTTP/1.", 7)) { free(a); return r; } *e = 0; size_t body = len - (e + 4 - a); const char *c = hdr(a, "content-length"), *t = hdr(a, "content-type"); int code = atoi(a + 9); if (!c && code == 204) body = 0; else if (!c || (size_t)atoll(c) != body) { free(a); return r; }
  if (t) { size_t i = 0; while (i < 79 && t[i] && t[i] != '\r') { r.type[i] = t[i]; i++; } } r.code = code; r.n = body; memmove(a, e + 4, body); a[body] = 0; r.p = a; return r; }

/* ---- settings waiting for the mini PC: q/<hash> holds "<path>\n<body>" ---- */
int core_local = 0;   // self-test: settings stay on the phone, the mini PC's copy is never changed
static int flush(void) { int left = 0; if (core_local) { char l[P]; snprintf(l, P, "%s/q", D); DIR *x = opendir(l); struct dirent *y; if (x) { while ((y = readdir(x))) left += y->d_name[0] != '.'; closedir(x); } return left; } pthread_mutex_lock(&mf); char d[P], f[P]; snprintf(d, P, "%s/q", D); DIR *q = opendir(d); struct dirent *e; if (q) { while ((e = readdir(q))) { if (e->d_name[0] == '.') continue; snprintf(f, P, "%s/q/%s", D, e->d_name); size_t n, m; pthread_mutex_lock(&mq); char *b = slurp(f, &n); pthread_mutex_unlock(&mq); if (!b) continue; char *nl = strchr(b, '\n'); if (!nl) { unlink(f); free(b); continue; } *nl = 0; Buf r = ask("POST", b, nl + 1, n - (nl + 1 - b), 2500); *nl = '\n'; free(r.p);
      if (r.code == 200 || r.code == 400) { pthread_mutex_lock(&mq); char *c = slurp(f, &m); if (c && m == n && !memcmp(b, c, n)) unlink(f); else left++; free(c); pthread_mutex_unlock(&mq); } else left++; free(b); if (!r.code) break; } closedir(q); } pthread_mutex_unlock(&mf); return left; }
static void *flusher(void *x) { flush(); return x; }
static void bg(void *(*f)(void *), void *x) { pthread_t t; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 512 << 10); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED); if (pthread_create(&t, &a, f, x)) free(x); pthread_attr_destroy(&a); }
static void keepname(char *f, const char *path) { snprintf(f, P, "%s/m/%016llx", D, fnv(path)); }
static char seen[64][40]; static int nseen;
/** newer copy of something we already have, once per start */
static void *renew(void *x) { char f[P]; pthread_mutex_lock(&mr); keepname(f, x); if (!strcmp(x, "/bundle")) flush(); Buf r = ask("GET", x, 0, 0, 4000); if (r.code == 200) spit(f, r.p, r.n); free(r.p); pthread_mutex_unlock(&mr); free(x); return 0; }
/** a newer page: used from the next start on */
static void *update(void *x) { char p[80], f[P]; snprintf(p, 80, "/webpack?have=%s", VER); Buf r = ask("GET", p, 0, 0, 5000); if (r.code == 200 && r.n > 1000 && !strncmp(r.p, "v ", 2)) { char v[40] = ""; sscanf(r.p, "v %39s", v); snprintf(f, P, "%s/web.bad", D); size_t n; char *bad = slurp(f, &n); if (!bad || strcmp(bad, v)) { snprintf(f, P, "%s/web.new", D); spit(f, r.p, r.n); } free(bad); } free(r.p); return x; }

/* ---- answering the page ---- */
static int reply(int s, int code, const char *type, const char *b, size_t n, const char *more) { char h[600]; int k = snprintf(h, sizeof h, "HTTP/1.1 %d X\r\nContent-Type: %s\r\nContent-Length: %zu\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n%s\r\n", code, type, n, more ? more : ""); return sendall(s, h, k) || (n && sendall(s, b, n)); }
static int say(int s, int code, const char *t) { return reply(s, code, "text/plain", t, strlen(t), 0); }
static const char *mime(const char *f) { const char *e = strrchr(f, '.'); e = e ? e + 1 : ""; return !strcmp(e, "html") ? "text/html; charset=utf-8" : !strcmp(e, "js") || !strcmp(e, "mjs") ? "text/javascript" : !strcmp(e, "wasm") ? "application/wasm" : !strcmp(e, "json") ? "application/json" : !strcmp(e, "png") ? "image/png" : "text/plain; charset=utf-8"; }
static int page(int s, const char *name) { if (PK) { char *l = PK, *end = strstr(PK, "\n\n"); if (end) { size_t at = end + 2 - PK; l = strchr(l, '\n') + 1; while (l < end + 1) { char n[200]; size_t z; if (sscanf(l, "%199s %zu", n, &z) != 2 || at + z > PKN) break; if (!strcmp(n, name)) return reply(s, 200, mime(name), PK + at, z, 0); at += z; l = strchr(l, '\n') + 1; } } } return say(s, 404, "not found"); }
static int undo(char *s) { char *o = s; for (; *s; s++) { if (*s == '%') { char h[3] = {s[1], s[1] ? s[2] : 0, 0}, *e; long v = strtol(h, &e, 16); if (e != h + 2 || !v) return -1; *o++ = v; s += 2; } else *o++ = *s; } *o = 0; return 0; }
/** a path inside the photo storage, or -1. Only these folders exist for the page. */
static int inside(char *out, const char *rel) { char r[900]; if (strlen(rel) > 890) return -1; strcpy(r, rel); if (undo(r)) return -1; if (strncmp(r, "raw", 3) && strncmp(r, "s", 1) && strncmp(r, "c", 1) && strncmp(r, "out", 3)) return -1; char *z = strchr(r, '/'); size_t top = z ? (size_t)(z - r) : strlen(r); if (!(top == 3 && (!strncmp(r, "raw", 3) || !strncmp(r, "out", 3))) && !(top == 1 && (*r == 's' || *r == 'c'))) return -1;
  for (char *p = r; p; p = strchr(p, '/')) { if (*p == '/') p++; if (*p == 0 || *p == '/' || *p == '.') return -1; } return snprintf(out, P, "%s/d/%s", D, r) < P ? 0 : -1; }
static void parents(const char *f) { char q[P]; strcpy(q, f); for (char *p = q + strlen(D) + 1; (p = strchr(p, '/')); p++) { *p = 0; mkdir(q, 0700); *p = '/'; } }
typedef struct { char *p; size_t n, cap; } Str;
static void add(Str *o, const char *b, size_t n) { if (o->n + n + 1 > o->cap) { o->cap = (o->n + n + 1) * 2; o->p = realloc(o->p, o->cap); } memcpy(o->p + o->n, b, n); o->n += n; o->p[o->n] = 0; }
static void addj(Str *o, const char *s, size_t n) { char u[8]; for (size_t i = 0; i < n; i++) { unsigned char c = s[i]; if (c == '"' || c == '\\') { u[0] = '\\'; u[1] = c; add(o, u, 2); } else if (c < 32) add(o, u, snprintf(u, 8, "\\u%04x", c)); else add(o, s + i, 1); } }
static void list(Str *o, const char *dir, const char *rel) { DIR *d = opendir(dir); struct dirent *e; char q[P], r[P]; struct stat s; if (!d) return; while ((e = readdir(d))) { if (e->d_name[0] == '.' || snprintf(q, P, "%s/%s", dir, e->d_name) >= P || snprintf(r, P, "%s%s", rel, e->d_name) >= P - 1 || stat(q, &s)) continue; if (S_ISDIR(s.st_mode)) { strcat(r, "/"); list(o, q, r); } else { char z[40]; add(o, o->n > 1 ? ",[\"" : "[\"", o->n > 1 ? 3 : 2); addj(o, r, strlen(r)); add(o, z, snprintf(z, 40, "\",%lld]", (long long)s.st_size)); } } closedir(d); }
static int storage(int s, const char *method, char *rel, const char *query, const char *h, int (*body)(void *, char *, int), void *c, long long n) { char f[P]; int get = !strcmp(method, "GET"); if (inside(f, rel)) return say(s, 400, "bad path");
  if (get && query && !strcmp(query, "list")) { Str o = {0}; add(&o, "[", 1); list(&o, f, ""); add(&o, "]", 1); int r = reply(s, 200, "application/json", o.p, o.n, 0); free(o.p); return r; }
  if (get) { int d = open(f, O_RDONLY); struct stat t; if (d < 0 || fstat(d, &t) || !S_ISREG(t.st_mode)) { if (d >= 0) close(d); return say(s, 404, "not found"); } long long a = 0, z = (long long)t.st_size - 1; const char *g = hdr(h, "range"); char m[120] = ""; int code = 200; if (g && sscanf(g, "bytes=%lld-%lld", &a, &z) >= 1) { if (z >= t.st_size) z = t.st_size - 1; if (a < 0 || a > z) { close(d); return say(s, 416, "range"); } code = 206; snprintf(m, sizeof m, "Content-Range: bytes %lld-%lld/%lld\r\n", a, z, (long long)t.st_size); }
    char x[600]; long long left = z - a + 1; int k = snprintf(x, sizeof x, "HTTP/1.1 %d X\r\nContent-Type: application/octet-stream\r\nContent-Length: %lld\r\nCache-Control: no-store\r\n%s\r\n", code, left, m), bad = sendall(s, x, k); char *b = malloc(1 << 18); lseek(d, a, SEEK_SET); while (!bad && left > 0) { ssize_t r = read(d, b, left < 1 << 18 ? left : 1 << 18); if (r <= 0) { bad = 1; break; } bad = sendall(s, b, r); left -= r; } free(b); close(d); return bad; }
  if (!strcmp(method, "PUT")) { char t[P]; tmpname(t); parents(f); int d = open(t, O_WRONLY | O_CREAT | O_TRUNC, 0600), bad = d < 0, full = bad; char *b = malloc(1 << 18); while (n > 0) { int r = body(c, b, n < 1 << 18 ? n : 1 << 18); if (r <= 0) { bad = 2; break; } n -= r; if (!bad) for (int k = 0; k < r;) { ssize_t w = write(d, b + k, r - k); if (w <= 0) { bad = 1; full = errno == ENOSPC; break; } k += w; } } free(b); if (d >= 0 && close(d)) bad |= 1; if (!bad && rename(t, f)) bad = 1; if (bad) { unlink(t); return bad == 2 ? -1 : say(s, full ? 507 : 500, "not written"); } return say(s, 200, "ok"); }
  if (!strcmp(method, "DELETE")) { wipe(f); return say(s, 200, "ok"); } return say(s, 405, "no"); }
static int proxied(int s, const char *path) { Buf r = ask("GET", path, 0, 0, 6000); int k; if (!r.code) return say(s, 503, "the mini PC cannot be reached"); if (r.code == 200) { char f[P]; keepname(f, path); spit(f, r.p, r.n); } k = reply(s, r.code, r.type[0] ? r.type : "application/octet-stream", r.p, r.n, 0); free(r.p); return k; }
static int kept(int s, const char *path) { char f[P]; size_t n; keepname(f, path); char *b = slurp(f, &n); if (!b) return proxied(s, path); int k = reply(s, 200, *b == '<' ? "text/xml" : "application/octet-stream", b, n, 0); free(b);
  if (strncmp(path, "/look?", 6) && strncmp(path, "/dcp", 4)) { int new = 1; pthread_mutex_lock(&ml); for (int i = 0; i < nseen; i++) if (!strcmp(seen[i], path)) new = 0; if (new && nseen < 64) snprintf(seen[nseen++], 40, "%s", path); pthread_mutex_unlock(&ml); if (new) bg(renew, strdup(path)); } return k; }
/** settings: the mini PC's copy, unless ours has changes it has not seen yet */
static int state(int s) { char f[P]; size_t n; keepname(f, "/state"); if (!flush()) { Buf r = ask("GET", "/state", 0, 0, 2500); if (r.code == 200) { spit(f, r.p, r.n); int k = reply(s, 200, "application/json", r.p, r.n, 0); free(r.p); return k; } free(r.p); } char *b = slurp(f, &n); if (!b) return say(s, 503, "the mini PC cannot be reached"); int k = reply(s, 200, "application/json", b, n, 0); free(b); return k; }
static int later(int s, const char *path, const char *key, const char *b, size_t n) { char f[P]; Str o = {0}; add(&o, path, strlen(path)); add(&o, "\n", 1); add(&o, b, n); snprintf(f, P, "%s/q/%016llx", D, fnv(key)); pthread_mutex_lock(&mq); int bad = spit(f, o.p, o.n);
  if (!bad && !strcmp(path, "/state")) { keepname(f, "/state"); char *old = slurp(f, 0), *m = old ? strstr(old, "\"machine\":\"") : 0, *e = m ? strchr(m + 11, '"') : 0; if (e) { o.n = 0; add(&o, "{", 1); add(&o, m, e + 1 - m); add(&o, ",\"prefs\":\"", 10); addj(&o, b, n); add(&o, "\"}", 2); bad = spit(f, o.p, o.n); } free(old); }
  pthread_mutex_unlock(&mq); free(o.p); if (bad) return say(s, 500, "not saved"); bg(flusher, 0); return say(s, 200, "ok"); }
static int setserver(const char *u) { char h[256], p[8] = "80"; int used = 0; if (sscanf(u, "http://%255[A-Za-z0-9.-]%n", h, &used) != 1) return -1; if (u[used] == ':') { int k = 0; if (sscanf(u + used, ":%7[0-9]%n", p, &k) != 1) return -1; used += k; } if (u[used] == '/') used++; if (u[used]) return -1; strcpy(HOST, h); strcpy(HPORT, p); snprintf(SERVER, sizeof SERVER, "http://%s:%s", h, p); return 0; }

typedef struct { int s; char in[16384]; size_t n, at; } Con;
static int body(void *x, char *b, int n) { Con *c = x; if (c->at < c->n) { size_t k = c->n - c->at; if (k > (size_t)n) k = n; memcpy(b, c->in + c->at, k); c->at += k; return k; } ssize_t r; do r = recv(c->s, b, n, 0); while (r < 0 && errno == EINTR); return r; }
static int answer(Con *c, char *h) { char m[10], u[2100]; const char *l = hdr(h, "content-length"); long long n = l ? atoll(l) : 0; if (sscanf(h, "%9s %2099s HTTP/1.", m, u) != 2 || hdr(h, "transfer-encoding") || n < 0) return -1; int s = c->s, get = !strcmp(m, "GET"), post = !strcmp(m, "POST"); if (hdr(h, "expect")) sendall(s, "HTTP/1.1 100 X\r\n\r\n", 18);
  size_t t = strlen(TOK); char *p = u; if (*p != '/' || strncmp(p + 1, TOK, t) || p[t + 1] != '/') { say(s, 403, "no"); return -1; } p += t + 1; char full[2100]; strcpy(full, p); char *q = strchr(p, '?'); if (q) *q++ = 0;
  if (!strncmp(p, "/d/", 3)) return storage(s, m, p + 3, q, h, body, c, n);
  char *b = 0; if (n) { if (n > 12 << 20) return -1; b = malloc(n + 1); long long k = 0; int r; while (k < n && (r = body(c, b + k, n - k)) > 0) k += r; if (k < n) { free(b); return -1; } b[n] = 0; } if (!b) b = calloc(1, 1);
  int r; char f[P];
  if (!strcmp(p, "/app/info")) { struct statvfs v; long long left = statvfs(D, &v) ? 0 : (long long)v.f_bavail * v.f_frsize; char j[600]; r = reply(s, 200, "application/json", j, snprintf(j, sizeof j, "{\"version\":\"%s\",\"server\":\"%s\",\"free\":%lld}", VER, SERVER, left), 0); }
  else if (!strcmp(p, "/app/ok") && post) { snprintf(f, P, "%s/web.try", D); unlink(f); r = say(s, 200, "ok"); }
  else if (!strcmp(p, "/app/server") && post) { if (setserver(b)) r = say(s, 400, "bad address"); else { snprintf(f, P, "%s/server", D); spit(f, SERVER, strlen(SERVER)); r = say(s, 200, "ok"); } }
  else if (!strcmp(p, "/state")) r = post ? later(s, "/state", "/state", b, n) : state(s);
  else if (!strcmp(p, "/own") && post) { char k[2100]; strcpy(k, full); char *g = strstr(k, "&gone"); if (g) *g = 0; r = later(s, full, k, b, n); }
  else if (get && (!strcmp(p, "/bundle") || !strcmp(p, "/presets") || !strcmp(p, "/looks") || !strcmp(p, "/look") || !strcmp(p, "/dcp"))) r = kept(s, full);
  else if (post && (!strcmp(p, "/relay") || !strcmp(p, "/allow") || !strcmp(p, "/log") || !strcmp(p, "/report"))) { Buf a = ask("POST", full, b, n, 6000); r = a.code ? reply(s, a.code, a.type[0] ? a.type : "text/plain", a.p, a.n, 0) : say(s, 503, "the mini PC cannot be reached"); free(a.p); }
  else if (get && !strncmp(p, "/files/", 7)) { Buf a = ask("GET", full, 0, 0, 6000); r = a.code ? reply(s, a.code, a.type[0] ? a.type : "text/plain", a.p, a.n, 0) : say(s, 503, "the mini PC cannot be reached"); free(a.p); }
  else r = get ? page(s, p[1] ? p + 1 : "index.html") : say(s, 405, "no");
  free(b); return r; }
static void *serve(void *x) { Con *c = calloc(1, sizeof *c); c->s = (int)(long)x; int on = 1; setsockopt(c->s, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#ifdef SO_NOSIGPIPE
  setsockopt(c->s, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
  for (;;) { char *e; c->in[c->n] = 0; while (!(e = strstr(c->in, "\r\n\r\n"))) { if (c->n >= sizeof c->in - 1) goto out; ssize_t r = recv(c->s, c->in + c->n, sizeof c->in - 1 - c->n, 0); if (r <= 0) goto out; c->n += r; c->in[c->n] = 0; }
    char *h = malloc(e + 5 - c->in); memcpy(h, c->in, e + 2 - c->in); h[e + 2 - c->in] = 0; c->at = e + 4 - c->in; int bad = answer(c, h); free(h); if (bad) break; memmove(c->in, c->in + c->at, c->n - c->at); c->n -= c->at; c->at = 0; }
out: close(c->s); free(c); return 0; }
static int listenon(int port) { int s = socket(AF_INET, SOCK_STREAM, 0), on = 1; struct sockaddr_in a = {0}; socklen_t l = sizeof a; if (s < 0) return -1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on); a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK); a.sin_port = htons(port); if (bind(s, (void *)&a, sizeof a) || listen(s, 64)) { close(s); return -1; } getsockname(s, (void *)&a, &l); PORT = ntohs(a.sin_port); return s; }
static void *door(void *x) { for (;;) { int c = accept(LS, 0, 0); if (c >= 0) { pthread_t t; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 512 << 10); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED); if (pthread_create(&t, &a, serve, (void *)(long)c)) close(c); pthread_attr_destroy(&a); continue; }
    if (errno == EINTR || errno == ECONNABORTED) continue; if (errno == EMFILE || errno == ENFILE) { usleep(50000); continue; } close(LS); while ((LS = listenon(PORT)) < 0) usleep(100000); } return x; }
void core_check(void) { int s = dial("127.0.0.1", ({ static char p[8]; snprintf(p, 8, "%d", PORT); p; }), 500); if (s >= 0) close(s); else shutdown(LS, SHUT_RDWR); bg(flusher, 0); }
const char *core_version(void) { return VER; }
static int usepack(const char *f) { size_t n; char *b = slurp(f, &n); if (!b) return -1; if (strncmp(b, "v ", 2) || !strstr(b, "\n\n")) { free(b); return -1; } PK = b; PKN = n; sscanf(b, "v %39s", VER); return 0; }
int core_start(const char *bundled, const char *data, const char *server, const char *token, int port) { char f[P], g[P], t[P]; size_t n; signal(SIGPIPE, SIG_IGN); snprintf(D, P, "%s", data); snprintf(TOK, sizeof TOK, "%s", token); mkdir(D, 0700); snprintf(f, P, "%s/tmp", D); wipe(f); const char *dirs[] = {"tmp", "m", "q", "d", "d/raw", "d/s", "d/c", "d/out"}; for (int i = 0; i < 8; i++) { snprintf(f, P, "%s/%s", D, dirs[i]); mkdir(f, 0700); }
  snprintf(f, P, "%s/server", D); char *sv = slurp(f, 0); if (!sv || setserver(sv)) setserver(server); free(sv);
  /* The page may have been updated from the mini PC. If a new one fails to start twice, go back to the one in the app. A freshly installed app wins over older updates. */
  snprintf(f, P, "%s/web.new", D); snprintf(g, P, "%s/web.pack", D); snprintf(t, P, "%s/web.try", D); if (usepack(bundled)) return 0; char base[P], *old; snprintf(base, P, "%s/web.base", D); old = slurp(base, 0); if (!old || strcmp(old, VER)) { unlink(f); unlink(g); unlink(t); char b[P]; snprintf(b, P, "%s/web.bad", D); unlink(b); spit(base, VER, strlen(VER)); } free(old); if (!rename(f, g)) unlink(t);
  char *tr = slurp(t, &n); int tries = tr ? atoi(tr) : 0; free(tr); char *keep = PK; if (!usepack(g)) { if (tries >= 2) { snprintf(f, P, "%s/web.bad", D); spit(f, VER, strlen(VER)); unlink(g); unlink(t); free(PK); usepack(bundled); } else { free(keep); char k[8]; spit(t, k, snprintf(k, 8, "%d", tries + 1)); } }
  if ((LS = listenon(port)) < 0 && (LS = listenon(0)) < 0) return 0; pthread_t th; if (pthread_create(&th, 0, door, 0)) return 0; bg(update, 0); return PORT; }
#ifdef CORE_MAIN
int main(int c, char **a) { if (c < 6) { fprintf(stderr, "core <web.pack> <data dir> <http://mini-pc:port> <token> <port>\n"); return 1; } core_local = c > 6; int p = core_start(a[1], a[2], a[3], a[4], atoi(a[5])); if (!p) { fprintf(stderr, "could not start\n"); return 1; } printf("http://127.0.0.1:%d/%s/\n", p, a[4]); fflush(stdout); char l[64]; while (fgets(l, 64, stdin)) core_check(); for (;;) pause(); }
#endif
