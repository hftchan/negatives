#!/bin/sh
# Builds web/lua.{mjs,wasm} and web/raw.{mjs,wasm} in the official Emscripten container.
set -e
cd "$(dirname "$0")"; W=${WORK:-$HOME/.cache/lr-work/wasm}; mkdir -p "$W"
[ -d "$W/lua-5.1.5" ] || curl -sL https://www.lua.org/ftp/lua-5.1.5.tar.gz | tar xz -C "$W"
[ -d "$W/LibRaw-0.21.4" ] || curl -sL https://www.libraw.org/data/LibRaw-0.21.4.tar.gz | tar xz -C "$W"
cat > "$W/make.sh" <<'M'
set -e
F="-O3 -sALLOW_MEMORY_GROWTH -sMODULARIZE -sEXPORT_ES6 -sENVIRONMENT=web,worker,node"
rm -rf /w/lua && cp -r /w/lua-5.1.5/src /w/lua && cd /w/lua && rm -f lua.c luac.c print.c
# Lightroom plug-ins are compiled with 64-bit sizes; WebAssembly has 32-bit ones. Read 64-bit sizes.
sed -i 's/^ size_t size;/ unsigned long long size;/; s/(char)sizeof(size_t);/(char)8;/' lundump.c
emcc $F -DLUA_ANSI -I. *.c /src/lua_glue.c -o /web/lua.mjs -sFORCE_FILESYSTEM -sEXPORTED_RUNTIME_METHODS=FS,ccall,UTF8ToString,stringToNewUTF8 -sSTACK_SIZE=2MB
mkdir -p /w/o3; cd /w/LibRaw-0.21.4
find src -name '*.cpp' ! -name '*_ph.cpp' | xargs -P 4 -I{} sh -c 'o=/w/o3/$(echo {} | tr / _).o; [ -s $o ] || em++ -O3 -msimd128 -fexceptions -DLIBRAW_NOTHREADS -DNO_LCMS -DNO_JASPER -DNO_JPEG -I. -w -c {} -o $o'
emcc -O3 -msimd128 -c /src/ljpeg.c -o /w/ljpeg.o
em++ $F -msimd128 -ffast-math -fexceptions -DLIBRAW_NOTHREADS -I. /src/raw_glue.cpp /w/o3/*.o /w/ljpeg.o -o /web/raw.mjs -sEXPORTED_FUNCTIONS=_malloc,_free -sEXPORTED_RUNTIME_METHODS=ccall,HEAPU8,HEAPU16,HEAP32,HEAPU32,UTF8ToString
ls -l /web
M
docker run --rm -u "$(id -u):$(id -g)" -e EM_CACHE=/w/emcache -v "$W":/w -v "$PWD/src":/src:ro -v "$PWD/web":/web emscripten/emsdk sh /w/make.sh
