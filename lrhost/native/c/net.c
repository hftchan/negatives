// What the app needs from the mini PC: your plug-in, camera profiles, film looks and settings. A copy is kept on the phone, so it works without the mini PC;
// settings changed in the meantime wait in q/ until it can be reached again. Local-first: cached state and assets load in 0 ms even offline.
#include "native.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#define P 1100
static char D[P], HOST[256], HPORT[8], SERVER[512], PREFIX[256]; static int core_local, is_https; static volatile int core_offline;
static NRHttpFn ext_http; static NRFileFn ext_file;
static pthread_mutex_t mq = PTHREAD_MUTEX_INITIALIZER, mf = PTHREAD_MUTEX_INITIALIZER, mr = PTHREAD_MUTEX_INITIALIZER, ml = PTHREAD_MUTEX_INITIALIZER;
typedef NRReply Buf;
void nr_net_set_http(NRHttpFn http_fn, NRFileFn file_fn) { ext_http = http_fn; ext_file = file_fn; }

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
/** one request to the mini PC; code 0 when offline, unreachable or cut short */
static Buf ask(const char *method, const char *path, const char *b, size_t n, int ms) { Buf r = {0}; char h[4096]; if (core_offline || !HOST[0] || strlen(path) > 3000) return r;
  if (is_https) { if (!ext_http) return r; char u[4096]; if (snprintf(u, sizeof u, "%s%s", SERVER, path) >= (int)sizeof u) return r; return ext_http(method, u, b, n); }
  int s = dial(HOST, HPORT, ms); if (s < 0) return r;
  int k = snprintf(h, sizeof h, "%s %s%s HTTP/1.0\r\nHost: %s:%s\r\nContent-Length: %zu\r\n\r\n", method, PREFIX, path, HOST, HPORT, n); size_t cap = 65536, len = 0; char *a = 0;
  if (!sendall(s, h, k) && (!n || !sendall(s, b, n))) { a = malloc(cap + 1); ssize_t g; while (a && (g = recv(s, a + len, cap - len, 0)) > 0) { len += g; if (len == cap) { char *z = realloc(a, (cap *= 2) + 1); if (!z) { free(a); a = 0; } else a = z; } } }
  close(s); if (!a) return r; a[len] = 0; char *e = strstr(a, "\r\n\r\n"); if (!e || strncmp(a, "HTTP/1.", 7)) { free(a); return r; } *e = 0; size_t body = len - (e + 4 - a); const char *c = hdr(a, "content-length"); int code = atoi(a + 9); if (!c && code == 204) body = 0; else if (!c || (size_t)atoll(c) != body) { free(a); return r; }
  r.code = code; r.n = body; memmove(a, e + 4, body); a[body] = 0; r.p = a; return r; }

/* ---- settings waiting for the mini PC: q/<hash> holds "<path>\n<body>" ---- */
static int flush(void) { int left = 0; if (core_local || core_offline) { char l[P]; snprintf(l, P, "%s/q", D); DIR *x = opendir(l); struct dirent *y; if (x) { while ((y = readdir(x))) left += y->d_name[0] != '.'; closedir(x); } return left; } pthread_mutex_lock(&mf); char d[P], f[P]; snprintf(d, P, "%s/q", D); DIR *q = opendir(d); struct dirent *e; if (q) { while ((e = readdir(q))) { if (e->d_name[0] == '.') continue; snprintf(f, P, "%s/q/%s", D, e->d_name); size_t n, m; pthread_mutex_lock(&mq); char *b = slurp(f, &n); pthread_mutex_unlock(&mq); if (!b) continue; char *nl = strchr(b, '\n'); if (!nl) { unlink(f); free(b); continue; } *nl = 0; Buf r = ask("POST", b, nl + 1, n - (nl + 1 - b), 2500); *nl = '\n'; free(r.p);
      if (r.code == 200 || r.code == 400) { pthread_mutex_lock(&mq); char *c = slurp(f, &m); if (c && m == n && !memcmp(b, c, n)) unlink(f); else left++; free(c); pthread_mutex_unlock(&mq); } else left++; free(b); if (!r.code) break; } closedir(q); } pthread_mutex_unlock(&mf); return left; }
static void *flusher(void *x) { flush(); return x; }
static void bg(void *(*f)(void *), void *x) { pthread_t t; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 512 << 10); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED); if (pthread_create(&t, &a, f, x)) free(x); pthread_attr_destroy(&a); }
static void keepname(char *f, const char *path) { snprintf(f, P, "%s/m/%016llx", D, fnv(path)); }
static char seen[64][40]; static int nseen;
/** newer copy of something we already have, once per start */
static void *renew(void *x) { if (core_offline) { free(x); return 0; } char f[P]; pthread_mutex_lock(&mr); keepname(f, x); if (!strcmp(x, "/bundle")) flush(); Buf r = ask("GET", x, 0, 0, 4000); if (r.code == 200) spit(f, r.p, r.n); free(r.p); pthread_mutex_unlock(&mr); free(x); return 0; }
static void *sync_state_bg(void *x) { (void)x; if (core_offline) return 0; if (!flush()) { char f[P]; keepname(f, "/state"); Buf r = ask("GET", "/state", 0, 0, 2500); if (r.code == 200) { pthread_mutex_lock(&mq); spit(f, r.p, r.n); pthread_mutex_unlock(&mq); } free(r.p); } return 0; }
typedef struct { char *p; size_t n, cap; } Str;
static void add(Str *o, const char *b, size_t n) { if (o->n + n + 1 > o->cap) { o->cap = (o->n + n + 1) * 2; o->p = realloc(o->p, o->cap); } memcpy(o->p + o->n, b, n); o->n += n; o->p[o->n] = 0; }
static void addj(Str *o, const char *s, size_t n) { char u[8]; for (size_t i = 0; i < n; i++) { unsigned char c = s[i]; if (c == '"' || c == '\\') { u[0] = '\\'; u[1] = c; add(o, u, 2); } else if (c < 32) add(o, u, snprintf(u, 8, "\\u%04x", c)); else add(o, s + i, 1); } }

int nr_net_cached(const char *path) { char f[P]; struct stat s; keepname(f, path); return stat(f, &s) == 0 && S_ISREG(s.st_mode); }
void nr_net_offline(int on) { core_offline = on ? 1 : 0; }
int nr_net_is_offline(void) { return core_offline; }

NRReply nr_net_get(const char *path) { char f[P]; Buf r = {0}; keepname(f, path); if ((r.p = slurp(f, &r.n))) { r.code = 200; if (!core_offline && strncmp(path, "/look?", 6) && strncmp(path, "/dcp", 4)) { int new = 1; pthread_mutex_lock(&ml); for (int i = 0; i < nseen; i++) if (!strcmp(seen[i], path)) new = 0; if (new && nseen < 64) snprintf(seen[nseen++], 40, "%s", path); pthread_mutex_unlock(&ml); if (new) bg(renew, strdup(path)); } return r; }
  if (core_offline) return r;
  r = ask("GET", path, 0, 0, 6000); if (r.code == 200) spit(f, r.p, r.n); return r; }
/** local-first settings: instant 0ms from cached copy on phone, refreshes quietly in background */
NRReply nr_net_state(void) { char f[P]; keepname(f, "/state"); Buf r = {0};
  pthread_mutex_lock(&mq); r.p = slurp(f, &r.n); pthread_mutex_unlock(&mq);
  if (r.p) { r.code = 200; if (!core_offline) bg(sync_state_bg, 0); return r; }
  if (core_offline) return r;
  if (!flush()) { for (int tries = 0; tries < 2; tries++) { r = ask("GET", "/state", 0, 0, 6000); if (r.code == 200) { spit(f, r.p, r.n); return r; } free(r.p); r.p = 0; if (r.code) { r.code = 0; break; } usleep(500000); } }
  return r; }
int nr_net_later(const char *path, const char *key, const char *b, size_t n) { char f[P]; Str o = {0}; add(&o, path, strlen(path)); add(&o, "\n", 1); add(&o, b, n); snprintf(f, P, "%s/q/%016llx", D, fnv(key)); pthread_mutex_lock(&mq); int bad = spit(f, o.p, o.n);
  if (!bad && !strcmp(path, "/state")) { keepname(f, "/state"); char *old = slurp(f, 0), *m = old ? strstr(old, "\"machine\":\"") : 0, *e = m ? strchr(m + 11, '"') : 0; if (e) { o.n = 0; add(&o, "{", 1); add(&o, m, e + 1 - m); add(&o, ",\"prefs\":\"", 10); addj(&o, b, n); add(&o, "\"}", 2); bad = spit(f, o.p, o.n); } free(old); }
  pthread_mutex_unlock(&mq); free(o.p); if (!bad && !core_offline) bg(flusher, 0); return !bad; }
static int setserver(const char *u) {
  char h[256], p[8] = "80", pref[256] = ""; int used = 0, https = 0;
  if (!strncmp(u, "https://", 8)) { https = 1; strcpy(p, "443"); if (sscanf(u + 8, "%255[A-Za-z0-9.-]%n", h, &used) != 1) return -1; used += 8; }
  else if (!strncmp(u, "http://", 7)) { if (sscanf(u + 7, "%255[A-Za-z0-9.-]%n", h, &used) != 1) return -1; used += 7; }
  else return -1;
  if (!h[0]) return -1;
  if (u[used] == ':') { int k = 0; if (sscanf(u + used, ":%7[0-9]%n", p, &k) != 1) return -1; used += k; }
  if (u[used] == '/') {
    size_t pl = strlen(u + used);
    while (pl > 0 && u[used + pl - 1] == '/') pl--;
    if (pl >= sizeof pref) return -1;
    for (size_t i = 0; i < pl; i++) { unsigned char c = (unsigned char)u[used + i]; if (c <= 32 || c == '?' || c == '#' || c == '"') return -1; }
    memcpy(pref, u + used, pl); pref[pl] = 0;
  } else if (u[used]) return -1;
  strcpy(HOST, h); strcpy(HPORT, p); strcpy(PREFIX, pref); is_https = https;
  int defport = (https && !strcmp(p, "443")) || (!https && !strcmp(p, "80"));
  if (defport) snprintf(SERVER, sizeof SERVER, "%s://%s%s", https ? "https" : "http", h, pref);
  else snprintf(SERVER, sizeof SERVER, "%s://%s:%s%s", https ? "https" : "http", h, p, pref);
  return 0;
}

NRReply nr_net_ask(const char *method, const char *path, const char *b, size_t n, int ms) { return ask(method, path, b, n, ms); }
/** sends a file without reading it into memory; http only. The status code, or 0 when it did not arrive */
int nr_net_upload(const char *path, const char *file) { char h[4096], *b = 0; struct stat st; int code = 0, s = -1; if (core_offline || is_https || !HOST[0] || strlen(path) > 3000) return 0;
  int d = open(file, O_RDONLY); if (d < 0) return 0; if (fstat(d, &st) || !S_ISREG(st.st_mode) || (s = dial(HOST, HPORT, 6000)) < 0) goto end;
  int k = snprintf(h, sizeof h, "POST %s%s HTTP/1.0\r\nHost: %s:%s\r\nContent-Type: application/octet-stream\r\nContent-Length: %lld\r\n\r\n", PREFIX, path, HOST, HPORT, (long long)st.st_size); if (!(b = malloc(65537)) || sendall(s, h, k)) goto end;
  long long left = st.st_size; ssize_t r; while (left > 0 && (r = read(d, b, left < 65536 ? left : 65536)) > 0) { if (sendall(s, b, r)) goto end; left -= r; } if (left) goto end;
  size_t n = 0; while (n < 65536 && (r = recv(s, b + n, 65536 - n, 0)) > 0) { n += r; b[n] = 0; if (strstr(b, "\r\n")) break; } b[n] = 0; if (n > 12 && !strncmp(b, "HTTP/1.", 7)) code = atoi(b + 9);
end: free(b); close(d); if (s >= 0) close(s); return code; }
NRReply nr_net_post(const char *path, const char *b, size_t n) { return ask("POST", path, b, n, 6000); }
int nr_net_file(const char *path, const char *to) { return nr_net_file_until(path, to, 0); }
int nr_net_file_until(const char *path, const char *to, const volatile int *stop) { char h[4096], part[P]; if (strlen(path) > 3000) return 0; if (core_offline || !HOST[0] || snprintf(part, sizeof part, "%s.part", to) >= (int)sizeof part) return 0;
  if (is_https) { if (!ext_file) return 0; char u[4096]; if (snprintf(u, sizeof u, "%s%s", SERVER, path) >= (int)sizeof u) return 0; return ext_file(u, to); }
  int s = dial(HOST, HPORT, 6000); if (s < 0) return 0; int k = snprintf(h, sizeof h, "GET %s%s HTTP/1.0\r\nHost: %s:%s\r\n\r\n", PREFIX, path, HOST, HPORT), ok = 0; char *b = malloc(65537), *e = 0; size_t n = 0; ssize_t r; if (sendall(s, h, k)) goto end;
  while (n < 65536 && (r = recv(s, b + n, 65536 - n, 0)) > 0) { n += r; b[n] = 0; if ((e = strstr(b, "\r\n\r\n"))) break; } if (!e || strncmp(b, "HTTP/1.", 7) || atoi(b + 9) != 200) goto end; *e = 0; const char *l = hdr(b, "content-length"); long long left = l ? atoll(l) : -1; if (left <= 0) goto end; int d = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0600); if (d < 0) goto end; size_t at = e + 4 - b;
  while (left > 0) { if (stop && *stop) break; if (at == n) { r = recv(s, b, 65536, 0); if (r <= 0) break; n = r; at = 0; } ssize_t w = write(d, b + at, n - at); if (w <= 0) break; at += w; left -= w; } ok = !close(d) && !left && !rename(part, to); if (!ok) unlink(part);
end: free(b); close(s); return ok; }
void nr_net_flush(void) { if (!core_offline) bg(flusher, 0); }
const char *nr_net_server(void) { return SERVER; }
int nr_net_set(const char *u) { if (setserver(u)) return 0; char f[P]; snprintf(f, P, "%s/server", D); spit(f, SERVER, strlen(SERVER)); return 1; }
int nr_net_start(const char *data, const char *server, int local) { char f[P]; signal(SIGPIPE, SIG_IGN); core_local = local; snprintf(D, P, "%s", data); mkdir(D, 0700); snprintf(f, P, "%s/tmp", D); wipe(f); const char *dirs[] = {"tmp", "m", "q", "d", "d/raw", "d/s", "d/c", "d/out"}; for (int i = 0; i < 8; i++) { snprintf(f, P, "%s/%s", D, dirs[i]); mkdir(f, 0700); }
  /* left over from the versions before 3, which had a web page inside */ const char *old[] = {"web.pack", "web.new", "web.try", "web.bad", "web.base"}; for (int i = 0; i < 5; i++) { snprintf(f, P, "%s/%s", D, old[i]); unlink(f); }
  /* the address typed in here stays, until a build with another address inside is installed */ char bf[P]; snprintf(f, P, "%s/server", D); snprintf(bf, P, "%s/server.built", D); char *sv = slurp(f, 0), *built = slurp(bf, 0);
  if (server[0] && (!built || strcmp(built, server)) && !setserver(server)) { spit(bf, server, strlen(server)); spit(f, SERVER, strlen(SERVER)); } else if (!sv || setserver(sv)) setserver(server); free(sv); free(built); return SERVER[0] != 0; }
