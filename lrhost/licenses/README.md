Other people's software compiled into `web/*.wasm`, and so into the apps:

| Part | Version | Source | Built by |
|---|---|---|---|
| LibRaw (used under LGPL 2.1) | 0.21.4 | https://www.libraw.org/data/LibRaw-0.21.4.tar.gz | `build.sh`, with `src/raw_glue.cpp` and `src/ljpeg.c` |
| Lua | 5.1.5, reads 64-bit sizes (one-line change in `build.sh`) | https://www.lua.org/ftp/lua-5.1.5.tar.gz | `build.sh` |
| ImageMagick | 7.1.1-47 | https://github.com/ImageMagick/ImageMagick/tree/7.1.1-47 | `build-magick.sh` |
| Little CMS | 2.16 | https://github.com/mm2/Little-CMS/releases/tag/lcms2.16 | `build-magick.sh` |
| LibTIFF | 4.6.0 | https://download.osgeo.org/libtiff/tiff-4.6.0.tar.gz | `build-magick.sh` |

The Emscripten runtime (MIT) is included by the compiler: https://github.com/emscripten-core/emscripten/blob/main/LICENSE

`native/c/xtrans.c` follows LibRaw's `src/demosaic/xtrans_demosaic.cpp` (Frank Markesteijn's algorithm), rewritten to be faster. It is used under the same LGPL 2.1.

The camera calibration numbers in `web/camraw.js`, `native/engine/Camraw.swift` and the Android `Camraw.kt`, and where Saturation belongs in the pipeline, were measured on Camera Raw by the RAWmakase project: https://github.com/pch/rawmakase (MIT, `RAWmakase.txt`).

The weights that tell which way up a photo is come from tinylens/image-orientation-small (Apache 2.0, `ImageOrientation.txt`). `tools/get_orient.sh` fetches and packs them.
