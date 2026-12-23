#!/bin/sh
# Builds web/im.{mjs,wasm}: ImageMagick command line with TIFF, PNM and colour management only.
set -e
cd "$(dirname "$0")"; W=${WORK:-$HOME/.cache/lr-work/wasm}; mkdir -p "$W/im"; cd "$W/im"
get() { [ -d "$2" ] || { mkdir "$2" && curl -fsSL "$1" | tar xz -C "$2" --strip-components=1; }; }
get https://github.com/mm2/Little-CMS/releases/download/lcms2.16/lcms2-2.16.tar.gz lcms &
get https://download.osgeo.org/libtiff/tiff-4.6.0.tar.gz tiff &
get https://github.com/ImageMagick/ImageMagick/archive/refs/tags/7.1.1-47.tar.gz im &
wait; cd - >/dev/null
cat > "$W/im/make.sh" <<'M'
set -e
OPT="-O3 -DNDEBUG -msimd128 -flto"
export CFLAGS="-O3 -DNDEBUG" PKG_CONFIG_PATH=/w/im/p/lib/pkgconfig EM_PKG_CONFIG_PATH=/w/im/p/lib/pkgconfig
P=/w/im/p; H="--host=i686-pc-linux-gnu --prefix=$P --disable-shared --enable-static"
[ -f $P/lib/liblcms2.a ] || (cd /w/im/lcms && emconfigure ./configure $H --without-jpeg --without-tiff --without-threads && emmake make -j4 -C src install && emmake make -C include install && emmake make install-pkgconfigDATA)
[ -f $P/lib/libtiff.a ] || (cd /w/im/tiff && emconfigure ./configure $H --disable-jpeg --disable-zlib --disable-lzma --disable-zstd --disable-webp --disable-jbig --disable-cxx --disable-tools --disable-tests --disable-contrib --disable-docs && emmake make -j4 -C port && emmake make -j4 -C libtiff install && emmake make install-pkgconfigDATA)
cd /w/im/im
# the container has no pkg-config: answer for the two libraries built above
cat > /w/im/pc <<'C'
#!/bin/sh
P=/w/im/p; case "$*" in *lcms2*) l=-llcms2;; *libtiff-4*) l=-ltiff;; *--atleast-pkgconfig-version*) exit 0;; *) exit 1;; esac
case "$*" in *--cflags*) echo "-I$P/include";; *--libs*) echo "-L$P/lib $l";; *--modversion*) echo 4.6.0;; esac
C
chmod +x /w/im/pc; export PKG_CONFIG=/w/im/pc
grep -q "^MAGICK_DELEGATES='.*lcms.*tiff" config.log 2>/dev/null || emconfigure ./configure $H --disable-openmp --disable-opencl --disable-dpc --disable-docs --disable-installed --without-modules --without-threads --without-magick-plus-plus --without-perl --without-bzlib --without-x --without-zip --without-zlib --without-zstd --without-freetype --without-fontconfig --without-heic --without-jpeg --without-jxl --without-openexr --without-openjp2 --without-pango --without-png --without-raw --without-raqm --without-rsvg --without-webp --without-wmf --without-xml --without-lzma --without-lqr --without-gvc --without-djvu --without-dps --without-fftw --without-flif --without-fpx --without-jbig --with-lcms --with-tiff --with-quantum-depth=16 --enable-hdri CPPFLAGS="-I$P/include" LDFLAGS="-L$P/lib"
grep -q "^MAGICK_DELEGATES='.*lcms.*tiff" config.log || { echo 'TIFF or colour management missing'; exit 1; }
[ "$(cat /w/im/im/.flags 2>/dev/null)" = "$OPT" ] || { make clean >/dev/null; echo "$OPT" > .flags; }
emmake make -j${J:-4} CFLAGS="$OPT" MagickCore/libMagickCore-7.Q16HDRI.la MagickWand/libMagickWand-7.Q16HDRI.la
emcc $OPT -I. -DMAGICKCORE_HDRI_ENABLE=1 -DMAGICKCORE_QUANTUM_DEPTH=16 utilities/magick.c MagickWand/.libs/*.a MagickCore/.libs/*.a $P/lib/libtiff.a $P/lib/liblcms2.a -o /web/im.mjs -sALLOW_MEMORY_GROWTH -sMODULARIZE -sEXPORT_ES6 -sENVIRONMENT=web,worker,node -sFORCE_FILESYSTEM -sINVOKE_RUN=0 -sEXIT_RUNTIME=0 -sSTACK_SIZE=5MB -sINITIAL_MEMORY=64MB -sEXPORTED_FUNCTIONS=_main,_fflush -sEXPORTED_RUNTIME_METHODS=FS,callMain
ls -l /web/im.*
M
docker run --rm -e J -u "$(id -u):$(id -g)" ${CPUS:+--cpus $CPUS} -e EM_CACHE=/w/emcache -v "$W":/w -v "$PWD/web":/web emscripten/emsdk bash /w/im/make.sh
