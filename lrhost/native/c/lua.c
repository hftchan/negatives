// Lua 5.1 for the plug-in. js(op, a, b) asks the app; files under /state, /plugin and /host are really in nr_root.
#include "native.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"
char nr_root[1100]; static lua_State *L; static NRHost host; static char *out;
int nr_real(const char *p, char *o) { static const char *in[] = {"/state", "/plugin", "/host"}; for (int i = 0; i < 3; i++) { size_t n = strlen(in[i]); if (!strncmp(p, in[i], n) && (!p[n] || p[n] == '/') && !strstr(p, "/../")) return snprintf(o, 2200, "%s%s", nr_root, p) < 2200; } snprintf(o, 2200, "%s", p); return 0; }
/* liolib, loslib and lauxlib are built with these in place of the system's (see deps.sh); nothing outside the folder can be opened */
FILE *nr_fopen(const char *p, const char *m) { char r[2200]; return nr_real(p, r) ? fopen(r, m) : 0; }
FILE *nr_freopen(const char *p, const char *m, FILE *f) { char r[2200]; return nr_real(p, r) ? freopen(r, m, f) : 0; }
int nr_remove(const char *p) { char r[2200]; return nr_real(p, r) ? remove(r) : -1; }
int nr_rename(const char *a, const char *b) { char r[2200], s[2200]; return nr_real(a, r) && nr_real(b, s) ? rename(r, s) : -1; }
int nr_system(const char *c) { (void)c; return -1; }
static int l_js(lua_State *S) { char *r = host(luaL_checkstring(S, 1), luaL_optstring(S, 2, NULL), luaL_optstring(S, 3, NULL)); if (!r) lua_pushnil(S); else { lua_pushstring(S, r); free(r); } return 1; }
void nr_lua_open(NRHost h) { host = h; L = luaL_newstate(); luaL_openlibs(L); lua_register(L, "js", l_js); }
const char *nr_lua_eval(const char *src) { if (!L) return "-lua not open"; int bad = luaL_loadstring(L, src) || lua_pcall(L, 0, 1, 0); size_t n; const char *s = lua_tolstring(L, -1, &n); if (!s) { s = ""; n = 0; } free(out); out = malloc(n + 2); out[0] = bad ? '-' : '+'; memcpy(out + 1, s, n); out[n + 1] = 0; lua_settop(L, 0); return out; }
void nr_lua_close(void) { if (L) lua_close(L); L = 0; }
