#!/bin/bash
# native/deps.sh <linux|iphoneos|iphonesimulator|android-arm64|android-x86_64> <outdir> : fetches and builds the libraries (LibRaw, Lua, Little CMS, libtiff, ImageMagick, JPEG XL) as static files: <outdir>/lib, <outdir>/include
set -euo pipefail
K=$1;mkdir -p "$2";O=$(cd "$2" && pwd);S=$O/src;mkdir -p "$S" "$O/lib" "$O/include" "$O/log";J=${J:-$(getconf _NPROCESSORS_ONLN)};H=$(cd "$(dirname "$0")" && pwd)
get(){ [ -f "$S/$2/.got" ]||{ mkdir -p "$S/$2";curl -fsSL --retry 3 "$1"|tar xz -C "$S/$2" --strip-components=1;touch "$S/$2/.got";}; }
get https://github.com/LibRaw/LibRaw/archive/refs/tags/0.21.4.tar.gz raw & get https://www.lua.org/ftp/lua-5.1.5.tar.gz lua & get https://github.com/mm2/Little-CMS/releases/download/lcms2.16/lcms2-2.16.tar.gz lcms & get https://download.osgeo.org/libtiff/tiff-4.6.0.tar.gz tiff &
get https://github.com/ImageMagick/ImageMagick/archive/refs/tags/7.1.1-47.tar.gz im & (get https://github.com/libjxl/libjxl/archive/refs/tags/v0.11.1.tar.gz jxl;cd "$S/jxl"
 # one of its nine downloads can be refused for a moment; those that arrived are not fetched again
 for wait in 5 20 60 0;do ./deps.sh >"$O/log/jxl-deps" 2>&1&&break;[ $wait = 0 ]&&{ echo "libjxl's own downloads failed:";tail -15 "$O/log/jxl-deps";exit 1;};sleep $wait;done) &
for p in $(jobs -p);do wait "$p";done
if [ "$K" = linux ];then CC=clang CXX=clang++ AR=ar RANLIB=ranlib T="" HOST=() CM=()
elif [ "$K" = android-arm64 ] || [ "$K" = android-x86_64 ];then
  NDK=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
  [ -n "$NDK" ] || { echo "Set ANDROID_NDK_HOME"; exit 1; }
  TB=$(ls -d "$NDK"/toolchains/llvm/prebuilt/*/bin | head -1)
  if [ "$K" = android-arm64 ];then
    CC="$TB/aarch64-linux-android31-clang"; CXX="$TB/aarch64-linux-android31-clang++"
    T="-march=armv8.2-a+fp16+dotprod"; HOST=(--host=aarch64-linux-android); ABI=arm64-v8a
  else
    CC="$TB/x86_64-linux-android31-clang"; CXX="$TB/x86_64-linux-android31-clang++"
    T=""; HOST=(--host=x86_64-linux-android); ABI=x86_64
  fi
  AR="$TB/llvm-ar"; RANLIB="$TB/llvm-ranlib"
  CM=(-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" -DANDROID_ABI=$ABI -DANDROID_PLATFORM=android-31 -DANDROID_STL=c++_static -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON -DBROTLI_BUILD_TOOLS=OFF)
else CC="$(xcrun -f clang)" CXX="$(xcrun -f clang++)" AR="$(xcrun -f ar)" RANLIB="$(xcrun -f ranlib)" R=$(xcrun --sdk $K --show-sdk-path) V=arm64-apple-ios17.0;[ $K = iphonesimulator ]&&V=$V-simulator;T="-target $V -isysroot $R";HOST=(--host=aarch64-apple-darwin);CM=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_MACOSX_BUNDLE=OFF -DBROTLI_BUILD_TOOLS=OFF -DCMAKE_OSX_SYSROOT=$K -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0);fi
F="$T -O3 -DNDEBUG -fPIC -w"
raw(){ [ -f "$O/lib/libraw.a" ]&&return;cd "$S/raw";python3 "$H/xtrans.py" src/demosaic/xtrans_demosaic.cpp;mkdir -p o;printf '%s\n' "$CXX $F -std=c++14 -ffast-math -DLIBRAW_NODLL -DNO_LCMS -DNO_JASPER -DNO_JPEG -I. -I$H/c -c \$1 -o o/\$(echo \$1|tr / _).o" >"$O/one";find src -name '*.cpp' ! -name '*_ph.cpp'|xargs -P $J -n 1 sh "$O/one";$AR rcs "$O/lib/libraw.a" o/*.o;cp -r libraw "$O/include/"; }
lua(){ [ -f "$O/lib/liblua.a" ]&&return;cd "$S/lua/src";python3 - <<'P'
import re
for f in('liolib.c','loslib.c','lauxlib.c','loadlib.c'):
    s=open(f).read()
    for n in('fopen','freopen','remove','rename','system'):s=re.sub(r'(?<![\w.>"])'+n+r'\(','nr_'+n+'(',s)
    s=s.replace('static int nr_','static int ') # Lua's own functions keep their names
    open(f,'w').write('#include <stdio.h>\nFILE *nr_fopen(const char*,const char*);FILE *nr_freopen(const char*,const char*,FILE*);int nr_remove(const char*),nr_rename(const char*,const char*),nr_system(const char*);\n'+s)
P
mkdir -p o;for f in *.c;do case $f in lua.c|luac.c|print.c);;*)$CC $F -DLUA_ANSI -c $f -o o/$f.o;;esac;done;$AR rcs "$O/lib/liblua.a" o/*.o;cp lua.h luaconf.h lauxlib.h lualib.h "$O/include/"; }
im(){ [ -f "$O/lib/libmagick.a" ]&&return;export CC CXX AR RANLIB CFLAGS="$F" CXXFLAGS="$F" LDFLAGS="$T"
 (cd "$S/lcms";./configure ${HOST[@]+"${HOST[@]}"} --prefix="$O" --disable-shared --enable-static --without-jpeg --without-tiff;make -j$J -C src install;make -C include install;make install-pkgconfigDATA)
 (cd "$S/tiff";./configure ${HOST[@]+"${HOST[@]}"} --prefix="$O" --disable-shared --enable-static --disable-jpeg --disable-zlib --disable-lzma --disable-zstd --disable-webp --disable-jbig --disable-cxx --disable-tools --disable-tests --disable-contrib --disable-docs --disable-libdeflate --disable-lerc;make -j$J -C port;make -j$J -C libtiff install;make install-pkgconfigDATA)
 cd "$S/im";cat >"$O/pc" <<C
#!/bin/sh
case "\$*" in *lcms2*) l=-llcms2;; *libtiff-4*) l=-ltiff;; *--atleast-pkgconfig-version*) exit 0;; *) exit 1;; esac
case "\$*" in *--cflags*) echo "-I$O/include";; *--libs*) echo "-L$O/lib \$l";; *--modversion*) echo 4.6.0;; esac
C
 chmod +x "$O/pc";export PKG_CONFIG="$O/pc" ac_cv_func_system=no;[ "$K" = linux ]||[ "$K" = android-arm64 ]||[ "$K" = android-x86_64 ]||export ac_cv_func_getentropy=no;[ "$K" = linux ]||{ python3 - <<'P'
import pathlib, re
pat = re.compile(r'(^|[^_a-zA-Z.>"])system\(')
for d in ('MagickCore', 'MagickWand'):
    for p in pathlib.Path(d).rglob('*.c'):
        s = p.read_text(errors='surrogateescape')
        n = pat.sub(r'\1nr_system(', s)
        if n != s: p.write_text(n, errors='surrogateescape')
P
 export CFLAGS="$F -include $H/c/nosystem.h"; }
 ./configure ${HOST[@]+"${HOST[@]}"} --prefix="$O" --disable-shared --enable-static --disable-openmp --disable-opencl --disable-dpc --disable-docs --disable-installed --without-modules --with-threads --without-utilities --without-magick-plus-plus --without-perl --without-bzlib --without-x --without-zip --without-zlib --without-zstd --without-freetype --without-fontconfig --without-heic --without-jpeg --without-jxl --without-openexr --without-openjp2 --without-pango --without-png --without-raw --without-raqm --without-rsvg --without-webp --without-wmf --without-xml --without-lzma --without-lqr --without-gvc --without-djvu --without-dps --without-fftw --without-flif --without-fpx --without-jbig --with-lcms --with-tiff --with-quantum-depth=16 --enable-hdri CPPFLAGS="-I$O/include" LDFLAGS="$T -L$O/lib"
 grep -q "^MAGICK_DELEGATES='.*lcms.*tiff" config.log;make -j$J MagickCore/libMagickCore-7.Q16HDRI.la MagickWand/libMagickWand-7.Q16HDRI.la;mkdir -p "$O/include/MagickCore" "$O/include/MagickWand";cp MagickCore/*.h "$O/include/MagickCore/";cp MagickWand/*.h "$O/include/MagickWand/";cp MagickWand/.libs/libMagickWand-7.Q16HDRI.a "$O/lib/libmagickwand.a";cp MagickCore/.libs/libMagickCore-7.Q16HDRI.a "$O/lib/libmagick.a"; }
jxl(){ [ -f "$O/lib/libjxl.a" ]&&return;cd "$S/jxl";unset CFLAGS CXXFLAGS LDFLAGS;G=();command -v ninja >/dev/null&&G=(-G Ninja);C_ARG=();[ "$K" = android-arm64 ]||[ "$K" = android-x86_64 ]||C_ARG=(-DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX");cmake -S . -B b ${G[@]+"${G[@]}"} ${CM[@]+"${CM[@]}"} ${C_ARG[@]+"${C_ARG[@]}"} -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DJPEGXL_ENABLE_TOOLS=OFF -DJPEGXL_ENABLE_DOXYGEN=OFF -DJPEGXL_ENABLE_MANPAGES=OFF -DJPEGXL_ENABLE_BENCHMARK=OFF -DJPEGXL_ENABLE_EXAMPLES=OFF -DJPEGXL_ENABLE_JNI=OFF -DJPEGXL_ENABLE_SJPEG=OFF -DJPEGXL_ENABLE_OPENEXR=OFF -DJPEGXL_ENABLE_SKCMS=ON -DJPEGXL_BUNDLE_LIBPNG=OFF -DJPEGXL_ENABLE_JPEGLI=OFF -DJPEGXL_ENABLE_TCMALLOC=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
 cmake --build b -j $J --target jxl jxl_threads;cp -r lib/include/jxl "$O/include/";cp b/lib/include/jxl/*.h "$O/include/jxl/";for f in $(find b -name '*.a' ! -name 'libjxl_dec*' ! -name '*gtest*' ! -name '*gmock*' ! -name '*testlib*');do cp $f "$O/lib/";done; }
rc=0;for f in raw lua im jxl;do (set -e;$f) >"$O/log/$f" 2>&1 & eval "p_$f=$!";done;for f in raw lua im jxl;do eval "q=\$p_$f";wait $q||{ echo "$f did not build:";tail -40 "$O/log/$f";rc=1;};done;ls -la "$O/lib";exit $rc
