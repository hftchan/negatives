/* Lua 5.1 for the browser. js(op, ...) calls out to JavaScript and returns a string or nil. */
#include <emscripten.h>
#include <stdlib.h>
#include <string.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
static lua_State *L;
EM_JS(char *, host_call, (const char *op, const char *a, const char *b), {
  const r = Module.host(UTF8ToString(op), a ? UTF8ToString(a) : null, b ? UTF8ToString(b) : null);
  return r == null ? 0 : stringToNewUTF8(String(r));
});
static int l_js(lua_State *S) {
  char *r = host_call(luaL_checkstring(S, 1), luaL_optstring(S, 2, NULL), luaL_optstring(S, 3, NULL));
  if (!r) lua_pushnil(S); else { lua_pushstring(S, r); free(r); }
  return 1;
}
EMSCRIPTEN_KEEPALIVE void lr_open(void) { L = luaL_newstate(); luaL_openlibs(L); lua_register(L, "js", l_js); }
static char *out;
/* run a chunk; result is "+text" or "-error" */
EMSCRIPTEN_KEEPALIVE const char *lr_eval(const char *src) {
  int bad = luaL_loadstring(L, src) || lua_pcall(L, 0, 1, 0);
  size_t n; const char *s = lua_tolstring(L, -1, &n); if (!s) { s = ""; n = 0; }
  free(out); out = malloc(n + 2); out[0] = bad ? '-' : '+'; memcpy(out + 1, s, n); out[n + 1] = 0;
  lua_settop(L, 0); return out;
}
