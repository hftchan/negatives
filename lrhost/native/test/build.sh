#!/bin/bash
# in the build image: our C, then the engine and the test program
set -e;H=$(cat /n/c/*|md5sum);[ "$H" = "$(cat /b/c.md5 2>/dev/null)" ]&&[ -f /b/libneg.a ]||{ /n/c/build.sh /o /b/libneg.a;echo "$H">/b/c.md5;};L=(/b/libneg.a /o/lib/libraw.a /o/lib/liblua.a /o/lib/libmagickwand.a /o/lib/libmagick.a /o/lib/libtiff.a /o/lib/liblcms2.a /o/lib/libjxl.a /o/lib/libjxl_threads.a /o/lib/libjxl_cms.a /o/lib/libbrotlienc.a /o/lib/libbrotlidec.a /o/lib/libbrotlicommon.a /o/lib/libhwy.a)
swiftc -O -swift-version 5 -import-objc-header /n/c/native.h /n/engine/*.swift /n/test/main.swift -o /b/neg "${L[@]}" -lstdc++ -lm -lz -lpthread
