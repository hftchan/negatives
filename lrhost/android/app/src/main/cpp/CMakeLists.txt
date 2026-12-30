cmake_minimum_required(VERSION 3.22.1)
project(negatives_jni LANGUAGES C CXX)

set(NATIVE_C_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../native/c")
set(ABI_LIBS_DIR "${NEGATIVES_LIBS_ROOT}/${ANDROID_ABI}")
if(NOT EXISTS "${ABI_LIBS_DIR}/lib/libraw.a")
    set(ABI_LIBS_DIR "${NEGATIVES_LIBS_ROOT}")
endif()

message(STATUS "Negatives JNI: C_DIR=${NATIVE_C_DIR} LIBS=${ABI_LIBS_DIR} ABI=${ANDROID_ABI}")

set(COMMON_FLAGS "-O3 -DNDEBUG -fPIC -Wno-unused-function -Wno-deprecated-declarations")
if(ANDROID_ABI STREQUAL "arm64-v8a")
    set(COMMON_FLAGS "${COMMON_FLAGS} -march=armv8.2-a+fp16+dotprod")
endif()

set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} ${COMMON_FLAGS} -std=gnu11 -ffp-contract=fast")
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} ${COMMON_FLAGS} -std=c++17")

add_library(negatives_jni SHARED
    negatives_jni.cpp
    "${NATIVE_C_DIR}/render.c"
    "${NATIVE_C_DIR}/film.c"
    "${NATIVE_C_DIR}/tools.c"
    "${NATIVE_C_DIR}/orient.c"
    "${NATIVE_C_DIR}/xtrans.c"
    "${NATIVE_C_DIR}/xfilm.c"
    "${NATIVE_C_DIR}/optics.c"
    "${NATIVE_C_DIR}/lua.c"
    "${NATIVE_C_DIR}/jxl.c"
    "${NATIVE_C_DIR}/net.c"
    "${NATIVE_C_DIR}/ljpeg.c"
    "${NATIVE_C_DIR}/zip.c"
    "${NATIVE_C_DIR}/magick.c"
    "${NATIVE_C_DIR}/raw.cpp"
)

target_include_directories(negatives_jni PRIVATE
    "${NATIVE_C_DIR}"
    "${ABI_LIBS_DIR}/include"
)

target_compile_definitions(negatives_jni PRIVATE
    LIBRAW_NODLL=1
    MAGICKCORE_QUANTUM_DEPTH=16
    MAGICKCORE_HDRI_ENABLE=1
)

# Android 17 mandatory 16 KB ELF page alignment
target_link_options(negatives_jni PRIVATE
    "-Wl,-z,max-page-size=16384"
    "-Wl,-z,common-page-size=16384"
)

# Discover all static archives built by deps.sh (libraw, liblua, libmagick*, libtiff, liblcms2, libjxl*, libbrotli*, libhwy, libskcms)
file(GLOB STATIC_LIBS "${ABI_LIBS_DIR}/lib/*.a")
if(NOT STATIC_LIBS)
    message(FATAL_ERROR "No static native libraries found in ${ABI_LIBS_DIR}/lib — run lrhost/native/deps.sh android-arm64 first")
endif()
message(STATUS "Linking static archives: ${STATIC_LIBS}")

target_link_libraries(negatives_jni PRIVATE
    -Wl,--start-group
    ${STATIC_LIBS}
    -Wl,--end-group
    GLESv3
    EGL
    android
    log
    z
    m
)
