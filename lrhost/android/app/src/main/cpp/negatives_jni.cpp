#include <jni.h>
#include <android/asset_manager_jni.h>
#include <android/log.h>
#include <GLES3/gl32.h>
#include <signal.h>
#include <unistd.h>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <memory>
#include <string>
#include <vector>
#include "tiff_export.h"

#include "native.h"
#include "orient.h"
#include "ultra_hdr.h"
#include <new>

#define LOG_TAG "NegativesJNI"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

static JavaVM *g_vm = nullptr;
static jclass g_bridgeClass = nullptr;
static jmethodID g_httpMethod = nullptr;
static jmethodID g_fileMethod = nullptr;
static jobject g_luaHostObj = nullptr;
static jmethodID g_luaHostMethod = nullptr;

static JNIEnv *getEnv(bool &attached) {
    attached = false;
    if (!g_vm) return nullptr;
    JNIEnv *env = nullptr;
    if (g_vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) == JNI_OK) {
        return env;
    }
    if (g_vm->AttachCurrentThread(&env, nullptr) == JNI_OK) {
        attached = true;
        return env;
    }
    return nullptr;
}

static void detachIfNeeded(bool attached) {
    if (attached && g_vm) g_vm->DetachCurrentThread();
}

// ---- HTTPS callback from net.c into Kotlin OkHttp ----
static NRReply jniHttpRequest(const char *method, const char *url, const char *body, size_t n) {
    NRReply reply = {nullptr, 0, 0};
    if (!method || !url || !g_bridgeClass || !g_httpMethod) return reply;
    bool attached = false;
    JNIEnv *env = getEnv(attached);
    if (!env) return reply;

    jstring jMethod = env->NewStringUTF(method);
    jstring jUrl = env->NewStringUTF(url);
    jbyteArray jBody = nullptr;
    if (body && n > 0) {
        jBody = env->NewByteArray(static_cast<jsize>(n));
        if (jBody) env->SetByteArrayRegion(jBody, 0, static_cast<jsize>(n), reinterpret_cast<const jbyte *>(body));
    }

    auto arr = static_cast<jobjectArray>(env->CallStaticObjectMethod(g_bridgeClass, g_httpMethod, jMethod, jUrl, jBody));
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        arr = nullptr;
    }
    if (arr && env->GetArrayLength(arr) >= 2) {
        jobject jCodeObj = env->GetObjectArrayElement(arr, 0);
        jobject jDataObj = env->GetObjectArrayElement(arr, 1);
        if (jCodeObj) {
            jclass intCls = env->FindClass("java/lang/Integer");
            jmethodID intVal = env->GetMethodID(intCls, "intValue", "()I");
            reply.code = env->CallIntMethod(jCodeObj, intVal);
            env->DeleteLocalRef(intCls);
            env->DeleteLocalRef(jCodeObj);
        }
        if (reply.code > 0 && jDataObj) {
            auto jBytes = static_cast<jbyteArray>(jDataObj);
            jsize len = env->GetArrayLength(jBytes);
            auto *buf = static_cast<char *>(malloc(static_cast<size_t>(len) + 1));
            if (buf) {
                if (len > 0) env->GetByteArrayRegion(jBytes, 0, len, reinterpret_cast<jbyte *>(buf));
                buf[len] = 0;
                reply.p = buf;
                reply.n = static_cast<size_t>(len);
            }
            env->DeleteLocalRef(jDataObj);
        } else if (jDataObj) {
            env->DeleteLocalRef(jDataObj);
        }
    }
    if (arr) env->DeleteLocalRef(arr);
    if (jBody) env->DeleteLocalRef(jBody);
    env->DeleteLocalRef(jUrl);
    env->DeleteLocalRef(jMethod);
    detachIfNeeded(attached);
    return reply;
}

static int jniFileDownload(const char *url, const char *to) {
    if (!url || !to || !g_bridgeClass || !g_fileMethod) return 0;
    bool attached = false;
    JNIEnv *env = getEnv(attached);
    if (!env) return 0;
    jstring jUrl = env->NewStringUTF(url);
    jstring jTo = env->NewStringUTF(to);
    jint ok = env->CallStaticIntMethod(g_bridgeClass, g_fileMethod, jUrl, jTo);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        ok = 0;
    }
    env->DeleteLocalRef(jTo);
    env->DeleteLocalRef(jUrl);
    detachIfNeeded(attached);
    return ok ? 1 : 0;
}

// ---- Lua host callback into Kotlin Engine ----
static char *jniLuaHost(const char *op, const char *a, const char *b) {
    if (!op || !g_luaHostObj || !g_luaHostMethod) return nullptr;
    bool attached = false;
    JNIEnv *env = getEnv(attached);
    if (!env) return nullptr;

    jstring jOp = env->NewStringUTF(op);
    jstring jA = a ? env->NewStringUTF(a) : env->NewStringUTF("");
    jstring jB = b ? env->NewStringUTF(b) : env->NewStringUTF("");
    auto jRes = static_cast<jstring>(env->CallObjectMethod(g_luaHostObj, g_luaHostMethod, jOp, jA, jB));
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        jRes = nullptr;
    }
    char *out = nullptr;
    if (jRes) {
        const char *utf = env->GetStringUTFChars(jRes, nullptr);
        if (utf) {
            out = strdup(utf);
            env->ReleaseStringUTFChars(jRes, utf);
        }
        env->DeleteLocalRef(jRes);
    }
    env->DeleteLocalRef(jB);
    env->DeleteLocalRef(jA);
    env->DeleteLocalRef(jOp);
    detachIfNeeded(attached);
    return out;
}

// ---- RAII NRPlan binder from JNI arrays ----
struct PlanScope {
    JNIEnv *env;
    NRPlan plan;
    jfloatArray fCurve = nullptr, fMain = nullptr, fR = nullptr, fG = nullptr, fB = nullptr, fHsv = nullptr, fLut = nullptr;
    jfloat *pCurve = nullptr, *pMain = nullptr, *pR = nullptr, *pG = nullptr, *pB = nullptr, *pHsv = nullptr, *pLut = nullptr;

    PlanScope(JNIEnv *e, jfloatArray scalars, jintArray ints,
              jfloatArray curve, jfloatArray main,
              jfloatArray r, jfloatArray g, jfloatArray b,
              jfloatArray hsv, jfloatArray lut)
        : env(e), fCurve(curve), fMain(main), fR(r), fG(g), fB(b), fHsv(hsv), fLut(lut) {
        memset(&plan, 0, sizeof(plan));
        jfloat sc[34] = {0};
        if (scalars) {
            jsize n = std::min<jsize>(34, env->GetArrayLength(scalars));
            env->GetFloatArrayRegion(scalars, 0, n, sc);
        }
        // Layout of scalars:
        // [0..2]=n, [3..11]=M, [12]=e, [13]=sat, [14]=amount, [15..23]=to, [24..32]=from
        plan.n[0] = sc[0]; plan.n[1] = sc[1]; plan.n[2] = sc[2];
        memcpy(plan.M, sc + 3, 9 * sizeof(float));
        plan.e = sc[12];
        plan.sat = sc[13];
        plan.amount = sc[14];
        memcpy(plan.to, sc + 15, 9 * sizeof(float));
        memcpy(plan.from, sc + 24, 9 * sizeof(float));

        jint iv[7] = {0};
        if (ints) {
            jsize n = std::min<jsize>(7, env->GetArrayLength(ints));
            env->GetIntArrayRegion(ints, 0, n, iv);
        }
        plan.H = iv[0]; plan.S = iv[1]; plan.V = iv[2]; plan.srgb = iv[3];
        plan.N = iv[4]; plan.gamma = iv[5]; plan.gamut = iv[6];

        if (fCurve) { pCurve = env->GetFloatArrayElements(fCurve, nullptr); plan.curve = pCurve; }
        if (fMain)  { pMain  = env->GetFloatArrayElements(fMain, nullptr);  plan.main = pMain; }
        if (fR)     { pR     = env->GetFloatArrayElements(fR, nullptr);     plan.rgb[0] = pR; }
        if (fG)     { pG     = env->GetFloatArrayElements(fG, nullptr);     plan.rgb[1] = pG; }
        if (fB)     { pB     = env->GetFloatArrayElements(fB, nullptr);     plan.rgb[2] = pB; }
        if (fHsv)   { pHsv   = env->GetFloatArrayElements(fHsv, nullptr);   plan.hsv = pHsv; }
        if (fLut)   { pLut   = env->GetFloatArrayElements(fLut, nullptr);   plan.lut = pLut; }
    }

    ~PlanScope() {
        if (pCurve) env->ReleaseFloatArrayElements(fCurve, pCurve, JNI_ABORT);
        if (pMain)  env->ReleaseFloatArrayElements(fMain, pMain, JNI_ABORT);
        if (pR)     env->ReleaseFloatArrayElements(fR, pR, JNI_ABORT);
        if (pG)     env->ReleaseFloatArrayElements(fG, pG, JNI_ABORT);
        if (pB)     env->ReleaseFloatArrayElements(fB, pB, JNI_ABORT);
        if (pHsv)   env->ReleaseFloatArrayElements(fHsv, pHsv, JNI_ABORT);
        if (pLut)   env->ReleaseFloatArrayElements(fLut, pLut, JNI_ABORT);
    }
};

static bool loadFilm(JNIEnv *env, jdoubleArray jValues, NFPhoto &p) {
    double v[NF_VALUES];
    if (!jValues || env->GetArrayLength(jValues) != NF_VALUES) return false;
    env->GetDoubleArrayRegion(jValues, 0, NF_VALUES, v);
    return nf_load(v, NF_VALUES, &p) != 0;
}

static bool loadTools(JNIEnv *env, jstring jTools, NFPhoto &p) {
    if (!jTools) return nf_tools(&p.tools, nullptr) != 0;
    const char *t = env->GetStringUTFChars(jTools, nullptr);
    if (!t) return false;
    const bool ok = nf_tools(&p.tools, t) != 0;
    env->ReleaseStringUTFChars(jTools, t);
    return ok;
}

/** What the light and detail tools need for a finished file: measured on a small copy of the whole scan, as on iPhone. box: the crop, 0..1 of area. */
struct FileFinish {
    NRFinish *fin = nullptr;
    FileFinish(JNIEnv *env, NRRaw *raw, jdoubleArray jFilm, jstring jTools, jintArray jArea, jfloatArray jBox, NRDevelop &d, NRPlan &plan) {
        NFPhoto p;
        if (!jFilm || !jTools || !jArea || !jBox || !loadFilm(env, jFilm, p) || !loadTools(env, jTools, p) || !p.tools.on) return;
        jint a[4]; jfloat box[4];
        env->GetIntArrayRegion(jArea, 0, 4, a);
        env->GetFloatArrayRegion(jBox, 0, 4, box);
        const int area[4] = {a[0], a[1], a[2], a[3]};
        int w = 0, h = 0;
        uint16_t *small = nr_raw_shrink(raw, area, 1100, &w, &h);
        if (!small) { failed = true; return; }
        fin = nf_finish(&p, small, w, h, box);
        free(small);
        for (int i = 0; i < 4; i++) d.area[i] = area[i];
        plan.fin = fin;
    }
    bool failed = false;
    ~FileFinish() { if (fin) nr_finish_free(fin); }
};

static jobjectArray makeReply(JNIEnv *env, const NRReply &r) {
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray out = env->NewObjectArray(2, objCls, nullptr);
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID valueOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jobject codeObj = env->CallStaticObjectMethod(intCls, valueOf, r.code);
    env->SetObjectArrayElement(out, 0, codeObj);
    if (r.p) {
        jbyteArray data = env->NewByteArray(static_cast<jsize>(r.n));
        if (r.n > 0) env->SetByteArrayRegion(data, 0, static_cast<jsize>(r.n), reinterpret_cast<const jbyte *>(r.p));
        env->SetObjectArrayElement(out, 1, data);
        env->DeleteLocalRef(data);
        free(r.p);
    }
    env->DeleteLocalRef(codeObj);
    env->DeleteLocalRef(intCls);
    env->DeleteLocalRef(objCls);
    return out;
}

extern "C" {

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *) {
    g_vm = vm;
    signal(SIGPIPE, SIG_IGN);
    JNIEnv *env = nullptr;
    if (vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass cls = env->FindClass("local/lrhost/negatives/engine/NativeBridge");
    if (cls) {
        g_bridgeClass = static_cast<jclass>(env->NewGlobalRef(cls));
        g_httpMethod = env->GetStaticMethodID(g_bridgeClass, "httpCallback", "(Ljava/lang/String;Ljava/lang/String;[B)[Ljava/lang/Object;");
        g_fileMethod = env->GetStaticMethodID(g_bridgeClass, "fileDownloadCallback", "(Ljava/lang/String;Ljava/lang/String;)I");
        if (g_httpMethod && g_fileMethod) {
            nr_net_set_http(jniHttpRequest, jniFileDownload);
        }
        env->DeleteLocalRef(cls);
    }
    return JNI_VERSION_1_6;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeSetCores(JNIEnv *, jclass, jint n) {
    nr_cores = n;
}

JNIEXPORT jdouble JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeBenchMemcpy(JNIEnv *, jclass, jlong bytes, jint iters) {
    return nr_bench_memcpy(static_cast<size_t>(bytes), iters);
}

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePageSize(JNIEnv *, jclass) {
    return static_cast<jint>(sysconf(_SC_PAGESIZE));
}

// ---- RAW ----
JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawOpen(JNIEnv *env, jclass, jstring jPath) {
    const char *path = env->GetStringUTFChars(jPath, nullptr);
    char json[16384];
    json[0] = 0;
    NRRaw *h = nr_raw_open(path, json, sizeof(json));
    env->ReleaseStringUTFChars(jPath, path);

    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray out = env->NewObjectArray(2, objCls, nullptr);
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longVal = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");
    jobject handleObj = env->CallStaticObjectMethod(longCls, longVal, reinterpret_cast<jlong>(h));
    jstring jJson = env->NewStringUTF(json);
    env->SetObjectArrayElement(out, 0, handleObj);
    env->SetObjectArrayElement(out, 1, jJson);
    env->DeleteLocalRef(jJson);
    env->DeleteLocalRef(handleObj);
    env->DeleteLocalRef(longCls);
    env->DeleteLocalRef(objCls);
    return out;
}

JNIEXPORT jintArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeScanReport(JNIEnv *env, jclass, jlong handle, jint quality) {
    NRRaw *raw = reinterpret_cast<NRRaw *>(handle);
    int w, h; float sc[3]; NRScanReport r{};
    if (!raw || !nr_raw_full(raw, quality, &w, &h, sc) || !nr_raw_report(raw, &r)) return nullptr;
    jint v[] = {r.spots, r.calibrated, r.hot, r.dust, r.lens};
    jintArray out = env->NewIntArray(5);
    if (out) env->SetIntArrayRegion(out, 0, 5, v);
    return out;
}

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawMarks(JNIEnv *env, jclass, jlong handle, jstring jText) {
    if (!handle || !jText) return 0;
    const char *text = env->GetStringUTFChars(jText, nullptr);
    if (!text) return 0;
    int n = nr_raw_marks(reinterpret_cast<NRRaw *>(handle), text);
    env->ReleaseStringUTFChars(jText, text);
    return n;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawClose(JNIEnv *, jclass, jlong handle) {
    if (handle) nr_raw_close(reinterpret_cast<NRRaw *>(handle));
}

JNIEXPORT jlongArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawShrink(JNIEnv *env, jclass, jlong handle, jintArray jCrop, jint maxLong) {
    if (!handle) return nullptr;
    jint cr[4] = {0, 0, 0, 0};
    env->GetIntArrayRegion(jCrop, 0, 4, cr);
    int w = 0, h = 0;
    uint16_t *p = nr_raw_shrink(reinterpret_cast<NRRaw *>(handle), cr, maxLong, &w, &h);
    if (!p) return nullptr;
    jlongArray out = env->NewLongArray(3);
    jlong vals[3] = {reinterpret_cast<jlong>(p), w, h};
    env->SetLongArrayRegion(out, 0, 3, vals);
    return out;
}

JNIEXPORT jlongArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePicShrink(JNIEnv *env, jclass, jlong ptr, jint w, jint h, jint maxLong) {
    if (!ptr) return nullptr;
    int ow = 0, oh = 0;
    uint16_t *p = nr_pic_shrink(reinterpret_cast<const uint16_t *>(ptr), w, h, maxLong, &ow, &oh);
    if (!p) return nullptr;
    jlongArray out = env->NewLongArray(3);
    jlong vals[3] = {reinterpret_cast<jlong>(p), ow, oh};
    env->SetLongArrayRegion(out, 0, 3, vals);
    return out;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePicFree(JNIEnv *, jclass, jlong ptr) {
    if (ptr) free(reinterpret_cast<void *>(ptr));
}

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePicReadBytes(JNIEnv *env, jclass, jlong ptr, jint bytes) {
    if (!ptr || bytes <= 0) return nullptr;
    jbyteArray out = env->NewByteArray(bytes);
    if (!out) return nullptr;
    env->SetByteArrayRegion(out, 0, bytes, reinterpret_cast<const jbyte *>(ptr));
    return out;
}

JNIEXPORT jlong JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePicFromBytes(JNIEnv *env, jclass, jbyteArray jBytes) {
    if (!jBytes) return 0;
    jsize n = env->GetArrayLength(jBytes);
    if (n <= 0) return 0;
    void *p = malloc(static_cast<size_t>(n));
    if (!p) return 0;
    env->GetByteArrayRegion(jBytes, 0, n, reinterpret_cast<jbyte *>(p));
    return reinterpret_cast<jlong>(p);
}

JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeHalfPixelAvg(JNIEnv *env, jclass, jlong ptr, jint w, jint h, jdouble x, jdouble y) {
    if (!ptr || w <= 0 || h <= 0) return nullptr;
    const auto *p = reinterpret_cast<const uint16_t *>(ptr);
    double c[3] = {0, 0, 0}, n = 0;
    float f[4] = {0};
    int cx = static_cast<int>(std::llround(x * (w - 1)));
    int cy = static_cast<int>(std::llround(y * (h - 1)));
    for (int j = -3; j <= 3; j++) {
        for (int k = -3; k <= 3; k++) {
            int X = cx + k, Y = cy + j;
            if (X < 0 || Y < 0 || X >= w || Y >= h) continue;
            n += 1.0;
            nr_half(p + 4 * (static_cast<size_t>(Y) * w + X), f, 4);
            c[0] += f[0]; c[1] += f[1]; c[2] += f[2];
        }
    }
    jfloat res[4] = {static_cast<float>(c[0]), static_cast<float>(c[1]), static_cast<float>(c[2]), static_cast<float>(n)};
    jfloatArray out = env->NewFloatArray(4);
    env->SetFloatArrayRegion(out, 0, 4, res);
    return out;
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawPack(JNIEnv *env, jclass, jlong handle, jint tw, jint th) {
    if (!handle) return nullptr;
    uint32_t *tiles = nullptr;
    int ntiles = 0;
    size_t sz = 0;
    uint8_t *buf = nr_raw_pack(reinterpret_cast<NRRaw *>(handle), tw, th, &tiles, &ntiles, &sz);
    std::unique_ptr<uint8_t, decltype(&free)> dataOwner(buf, free);
    std::unique_ptr<uint32_t, decltype(&free)> tileOwner(tiles, free);
    if (!buf || !tiles || sz > INT32_MAX) return nullptr;

    jclass objCls = env->FindClass("java/lang/Object");
    if (!objCls) return nullptr;
    jobjectArray out = env->NewObjectArray(2, objCls, nullptr);
    if (!out) return nullptr;
    jbyteArray jData = env->NewByteArray(static_cast<jsize>(sz));
    if (!jData) return nullptr;
    env->SetByteArrayRegion(jData, 0, static_cast<jsize>(sz), reinterpret_cast<const jbyte *>(buf));
    dataOwner.reset();
    if (env->ExceptionCheck()) return nullptr;
    jintArray jTiles = env->NewIntArray(ntiles);
    if (!jTiles) return nullptr;
    env->SetIntArrayRegion(jTiles, 0, ntiles, reinterpret_cast<const jint *>(tiles));
    if (env->ExceptionCheck()) return nullptr;
    env->SetObjectArrayElement(out, 0, jData);
    env->SetObjectArrayElement(out, 1, jTiles);
    return out;
}

JNIEXPORT jlongArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRawFullHalf(JNIEnv *env, jclass, jlong handle, jint best, jintArray jCrop) {
    if (!handle) return nullptr;
    int w = 0, h = 0;
    float sc[3] = {0, 0, 0};
    const uint16_t *px = nr_raw_full(reinterpret_cast<NRRaw *>(handle), best, &w, &h, sc);
    if (!px) return nullptr;
    jint cr[4] = {0, 0, w, h};
    env->GetIntArrayRegion(jCrop, 0, 4, cr);
    uint16_t *o = nr_full_half(px, w, sc, cr);
    if (!o) return nullptr;
    jlongArray out = env->NewLongArray(3);
    jlong vals[3] = {reinterpret_cast<jlong>(o), cr[2], cr[3]};
    env->SetLongArrayRegion(out, 0, 3, vals);
    return out;
}

// ---- Splines, Render, FilmLab Analysis, Develop ----
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeSpline(JNIEnv *env, jclass, jdoubleArray jPts) {
    jsize count = jPts ? env->GetArrayLength(jPts) : 0;
    jdouble *pts = count > 0 ? env->GetDoubleArrayElements(jPts, nullptr) : nullptr;
    float lut[NR_T];
    nr_spline(pts, count, lut);
    if (pts) env->ReleaseDoubleArrayElements(jPts, pts, JNI_ABORT);
    jfloatArray out = env->NewFloatArray(NR_T);
    env->SetFloatArrayRegion(out, 0, NR_T, lut);
    return out;
}

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeRenderPic(
    JNIEnv *env, jclass, jlong picPtr, jint pw, jint ph,
    jint x0, jint y0, jint cw, jint ch, jint outW, jint outH,
    jfloatArray scalars, jintArray ints,
    jfloatArray curve, jfloatArray main, jfloatArray r, jfloatArray g, jfloatArray b, jfloatArray hsv, jfloatArray lut,
    jfloatArray jSpaceM, jint spaceCurve, jint bits, jint stride, jlong finish) {
    if (!picPtr || outW <= 0 || outH <= 0) return nullptr;
    PlanScope ps(env, scalars, ints, curve, main, r, g, b, hsv, lut);
    size_t n = static_cast<size_t>(outW) * outH;
    auto *tmp = static_cast<float *>(malloc(n * 3 * sizeof(float)));
    if (!tmp) return nullptr;
    nr_cut(reinterpret_cast<const uint16_t *>(picPtr), pw, ph, x0, y0, cw, ch, outW, outH, tmp);
    if (finish) {
        const float place[4] = {float(x0) / pw, float(y0) / ph, float(x0 + cw) / pw, float(y0 + ch) / ph};
        nr_finish_part(reinterpret_cast<const NRFinish *>(finish), tmp, outW, outH, place);
    }
    nr_render(&ps.plan, tmp, tmp, n);
    size_t outBytes = n * static_cast<size_t>(stride) * static_cast<size_t>(bits / 8);
    jbyteArray out = env->NewByteArray(static_cast<jsize>(outBytes));
    if (out) {
        jbyte *dst = env->GetByteArrayElements(out, nullptr);
        float m[9];
        const float *mp = nullptr;
        if (jSpaceM) {
            env->GetFloatArrayRegion(jSpaceM, 0, 9, m);
            mp = m;
        }
        nr_space(tmp, n, mp, spaceCurve, bits, stride, dst);
        env->ReleaseByteArrayElements(out, dst, 0);
    }
    free(tmp);
    return out;
}

static inline double srgbToLinD(double x) {
    double v = x < 0.0 ? 0.0 : (x > 1.0 ? 1.0 : x);
    return v <= 0.04045 ? v / 12.92 : std::pow((v + 0.055) / 1.055, 2.4);
}

JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeAnalyzeFilmLab(
    JNIEnv *env, jclass, jlong picPtr, jint pw, jint ph,
    jint x0, jint y0, jint cw, jint ch, jint outW, jint outH,
    jfloatArray scalars, jintArray ints,
    jfloatArray curve, jfloatArray main, jfloatArray r, jfloatArray g, jfloatArray b, jfloatArray hsv, jfloatArray lut,
    jdoubleArray jQuantiles) {
    if (!picPtr || outW <= 0 || outH <= 0 || !jQuantiles) return nullptr;
    PlanScope ps(env, scalars, ints, curve, main, r, g, b, hsv, lut);
    size_t count = static_cast<size_t>(outW) * outH;
    std::vector<float> buf(count * 3);
    nr_cut(reinterpret_cast<const uint16_t *>(picPtr), pw, ph, x0, y0, cw, ch, outW, outH, buf.data());
    nr_render(&ps.plan, buf.data(), buf.data(), count);

    const int bins = 2048;
    std::vector<int> hist(3 * bins, 0);
    int valid = 0;
    for (size_t i = 0; i < count; i++) {
        double rr = buf[3 * i], gg = buf[3 * i + 1], bb = buf[3 * i + 2];
        if ((rr >= 0.995 && gg >= 0.995 && bb >= 0.995) || (rr <= 0.035 && gg <= 0.035 && bb <= 0.035)) continue;
        hist[0 * bins + std::clamp(static_cast<int>(rr * (bins - 1) + 0.5), 0, bins - 1)]++;
        hist[1 * bins + std::clamp(static_cast<int>(gg * (bins - 1) + 0.5), 0, bins - 1)]++;
        hist[2 * bins + std::clamp(static_cast<int>(bb * (bins - 1) + 0.5), 0, bins - 1)]++;
        valid++;
    }
    if (valid < std::max(16, static_cast<int>(count / 10))) {
        std::fill(hist.begin(), hist.end(), 0);
        valid = static_cast<int>(count);
        for (size_t i = 0; i < count; i++) {
            for (int c = 0; c < 3; c++) {
                double v = buf[3 * i + c];
                hist[c * bins + std::clamp(static_cast<int>(v * (bins - 1) + 0.5), 0, bins - 1)]++;
            }
        }
    }

    jsize qn = env->GetArrayLength(jQuantiles);
    std::vector<double> qs(static_cast<size_t>(qn));
    env->GetDoubleArrayRegion(jQuantiles, 0, qn, qs.data());
    std::vector<double> outVals(3 * static_cast<size_t>(qn), 0.0);

    for (int c = 0; c < 3; c++) {
        int cum = 0, qi = 0;
        for (int bIdx = 0; bIdx < bins; bIdx++) {
            cum += hist[c * bins + bIdx];
            while (qi < qn && static_cast<double>(cum) >= qs[qi] * static_cast<double>(valid)) {
                double x = (bIdx + 0.5) / bins;
                double lin = std::max(1e-5, srgbToLinD(x));
                outVals[c * qn + qi] = -std::log10(lin);
                qi++;
            }
        }
        while (qi < qn) {
            outVals[c * qn + qi] = -std::log10(std::max(1e-5, srgbToLinD(1.0)));
            qi++;
        }
    }
    jdoubleArray out = env->NewDoubleArray(3 * qn);
    env->SetDoubleArrayRegion(out, 0, 3 * qn, outVals.data());
    return out;
}

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeDevelop(
    JNIEnv *env, jclass, jlong handle, jint best, jintArray jCrop, jint rot, jint outW, jint outH,
    jfloat sharpen, jfloatArray jSpaceM, jint spaceCurve, jint bits, jint stride,
    jfloatArray scalars, jintArray ints,
    jfloatArray curve, jfloatArray main, jfloatArray r, jfloatArray g, jfloatArray b, jfloatArray hsv, jfloatArray lut,
    jdoubleArray jFilm, jstring jTools, jintArray jArea, jfloatArray jBox) {
    if (!handle || outW <= 0 || outH <= 0 || (bits != 8 && bits != 16) ||
        (stride != 3 && stride != 4) || outW > INT32_MAX / outH / stride / (bits / 8)) return nullptr;
    int rw = 0, rh = 0;
    float sc[3] = {0, 0, 0};
    const uint16_t *px = nr_raw_full(reinterpret_cast<NRRaw *>(handle), best, &rw, &rh, sc);
    if (!px) return nullptr;

    PlanScope ps(env, scalars, ints, curve, main, r, g, b, hsv, lut);
    jint cr[4] = {0, 0, rw, rh};
    env->GetIntArrayRegion(jCrop, 0, 4, cr);

    NRDevelop d{};
    d.px = px; d.w = rw; d.h = rh;
    d.scale[0] = sc[0]; d.scale[1] = sc[1]; d.scale[2] = sc[2];
    memcpy(d.crop, cr, sizeof(cr));
    d.rot = rot; d.W = outW; d.H = outH; d.sharpen = sharpen;
    env->GetFloatArrayRegion(jSpaceM, 0, 9, d.M);
    d.curve = spaceCurve; d.bits = bits; d.stride = stride;
    FileFinish finish(env, reinterpret_cast<NRRaw *>(handle), jFilm, jTools, jArea, jBox, d, ps.plan);
    if (finish.failed) return nullptr;

    size_t outBytes = static_cast<size_t>(outW) * outH * static_cast<size_t>(stride) * static_cast<size_t>(bits / 8);
    jbyteArray out = env->NewByteArray(static_cast<jsize>(outBytes));
    if (!out) return nullptr;
    jbyte *dst = env->GetByteArrayElements(out, nullptr);
    if (!dst) return nullptr;
    int ok = nr_develop(&d, &ps.plan, dst, nullptr);
    env->ReleaseByteArrayElements(out, dst, ok ? 0 : JNI_ABORT);
    return ok ? out : nullptr;
}

// Android Ultra HDR (ISO 21496-1 Gain Map): develops 16-bit full precision, outputs 8-bit SDR RGBA + half-res ALPHA_8 highlight gain map
JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeDevelopUltraHdr(
    JNIEnv *env, jclass, jlong handle, jint best, jintArray jCrop, jint rot, jint outW, jint outH,
    jfloat sharpen, jfloatArray jSpaceM, jint spaceCurve,
    jfloatArray scalars, jintArray ints,
    jfloatArray curve, jfloatArray main, jfloatArray r, jfloatArray g, jfloatArray b, jfloatArray hsv, jfloatArray lut,
    jdoubleArray jFilm, jstring jTools, jintArray jArea, jfloatArray jBox) {
    if (!handle || outW <= 0 || outH <= 0 || outW > INT32_MAX / outH / 4) return nullptr;
    int rw = 0, rh = 0;
    float sc[3] = {0, 0, 0};
    const uint16_t *px = nr_raw_full(reinterpret_cast<NRRaw *>(handle), best, &rw, &rh, sc);
    if (!px) return nullptr;

    PlanScope ps(env, scalars, ints, curve, main, r, g, b, hsv, lut);
    jint cr[4] = {0, 0, rw, rh};
    env->GetIntArrayRegion(jCrop, 0, 4, cr);

    NRDevelop d{};
    d.px = px; d.w = rw; d.h = rh;
    d.scale[0] = sc[0]; d.scale[1] = sc[1]; d.scale[2] = sc[2];
    memcpy(d.crop, cr, sizeof(cr));
    d.rot = rot; d.W = outW; d.H = outH; d.sharpen = sharpen;
    env->GetFloatArrayRegion(jSpaceM, 0, 9, d.M);
    d.curve = spaceCurve; d.bits = 16; d.stride = 3;
    FileFinish finish(env, reinterpret_cast<NRRaw *>(handle), jFilm, jTools, jArea, jBox, d, ps.plan);
    if (finish.failed) return nullptr;

    const size_t npx = static_cast<size_t>(outW) * outH;
    std::unique_ptr<uint16_t[]> rgb(new (std::nothrow) uint16_t[npx * 3]);
    if (!rgb || !nr_develop(&d, &ps.plan, rgb.get(), nullptr)) return nullptr;

    const int gmW = ultra_hdr::half(outW), gmH = ultra_hdr::half(outH);
    jbyteArray jGain = env->NewByteArray(gmW * gmH);
    if (!jGain) return nullptr;
    jbyte *gain = env->GetByteArrayElements(jGain, nullptr);
    if (!gain) return nullptr;
    ultra_hdr::GainMap map{rgb.get(), outW, outH, reinterpret_cast<uint8_t *>(gain)};
    nr_parallel(gmH, ultra_hdr::gain_row, &map);
    env->ReleaseByteArrayElements(jGain, gain, 0);
    if (env->ExceptionCheck()) return nullptr;

    // SetByteArrayRegion avoids a second full-size temporary JNI array.
    const auto *sdr = ultra_hdr::compact_sdr(rgb.get(), npx);
    jbyteArray jSdr = env->NewByteArray(static_cast<jsize>(npx * 4));
    if (!jSdr) return nullptr;
    env->SetByteArrayRegion(jSdr, 0, static_cast<jsize>(npx * 4), reinterpret_cast<const jbyte *>(sdr));
    rgb.reset();
    if (env->ExceptionCheck()) return nullptr;

    jclass objCls = env->FindClass("java/lang/Object");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intVal = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jobjectArray out = env->NewObjectArray(4, objCls, nullptr);
    if (!out) return nullptr;
    env->SetObjectArrayElement(out, 0, jSdr);
    env->SetObjectArrayElement(out, 1, jGain);
    env->SetObjectArrayElement(out, 2, env->CallStaticObjectMethod(intCls, intVal, gmW));
    env->SetObjectArrayElement(out, 3, env->CallStaticObjectMethod(intCls, intVal, gmH));
    env->DeleteLocalRef(jSdr);
    env->DeleteLocalRef(jGain);
    env->DeleteLocalRef(intCls);
    env->DeleteLocalRef(objCls);
    return out;
}

// ---- TIFF (8/16-bit + LZW + ICC) via libtiff ----
JNIEXPORT jboolean JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeWriteTiff(
    JNIEnv *env, jclass, jint fd, jbyteArray jPixels, jint w, jint h, jint bits, jboolean lzw,
    jbyteArray jIcc, jstring jMake, jstring jModel, jstring jDate) {
    if (!jPixels || w <= 0 || h <= 0 || (bits != 8 && bits != 16) ||
        w > env->GetArrayLength(jPixels) / h / 3 / (bits / 8)) return JNI_FALSE;
    auto metadata = [&](TIFF *tif) {
        auto tag = [&](uint32_t id, jstring text) {
            if (!text) return true;
            const char *s = env->GetStringUTFChars(text, nullptr);
            if (!s) return false;
            bool ok = !*s || TIFFSetField(tif, id, s);
            env->ReleaseStringUTFChars(text, s);
            return ok;
        };
        if (!tag(TIFFTAG_MAKE, jMake) || !tag(TIFFTAG_MODEL, jModel) || !tag(TIFFTAG_DATETIME, jDate)) return false;
        if (!jIcc) return true;
        jsize length = env->GetArrayLength(jIcc);
        jbyte *icc = env->GetByteArrayElements(jIcc, nullptr);
        if (!icc) return false;
        bool ok = TIFFSetField(tif, TIFFTAG_ICCPROFILE, static_cast<uint32_t>(length), icc) != 0;
        env->ReleaseByteArrayElements(jIcc, icc, JNI_ABORT);
        return ok;
    };
    auto row = [&](int offset, int length, uint8_t *out) {
        env->GetByteArrayRegion(jPixels, offset, length, reinterpret_cast<jbyte *>(out));
        return !env->ExceptionCheck();
    };
    return tiff_export::write_rgb(fd, w, h, bits, lzw, metadata, row) ? JNI_TRUE : JNI_FALSE;
}

// ---- colour profile of a finished file ----
JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeIcc(JNIEnv *env, jclass, jfloatArray jM, jint curve, jstring jName) {
    float m[9]; uint8_t buf[NR_ICC];
    if (!jM || env->GetArrayLength(jM) != 9) return nullptr;
    env->GetFloatArrayRegion(jM, 0, 9, m);
    const char *name = jName ? env->GetStringUTFChars(jName, nullptr) : nullptr;
    int n = nr_icc(m, curve, name, buf);
    if (name) env->ReleaseStringUTFChars(jName, name);
    if (n <= 0) return nullptr;
    jbyteArray out = env->NewByteArray(n);
    if (out) env->SetByteArrayRegion(out, 0, n, reinterpret_cast<const jbyte *>(buf));
    return out;
}

// ---- JPEG XL ----
JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeEncodeJxl(
    JNIEnv *env, jclass, jbyteArray jRgb, jint w, jint h, jint bits, jfloat distance, jboolean lossless, jint effort,
    jbyteArray jIcc, jbyteArray jExif) {
    if (!jRgb || w <= 0 || h <= 0 || (bits != 8 && bits != 16) ||
        w > env->GetArrayLength(jRgb) / h / 3 / (bits / 8)) return nullptr;
    jbyte *rgb = env->GetByteArrayElements(jRgb, nullptr);
    if (!rgb) return nullptr;
    jbyte *icc = jIcc ? env->GetByteArrayElements(jIcc, nullptr) : nullptr;
    if (jIcc && !icc) { env->ReleaseByteArrayElements(jRgb, rgb, JNI_ABORT); return nullptr; }
    jsize iccLen = jIcc ? env->GetArrayLength(jIcc) : 0;
    jbyte *exif = jExif ? env->GetByteArrayElements(jExif, nullptr) : nullptr;
    if (jExif && !exif) {
        if (icc) env->ReleaseByteArrayElements(jIcc, icc, JNI_ABORT);
        env->ReleaseByteArrayElements(jRgb, rgb, JNI_ABORT);
        return nullptr;
    }
    jsize exifLen = jExif ? env->GetArrayLength(jExif) : 0;

    size_t outLen = 0;
    uint8_t *res = nr_jxl(rgb, w, h, bits, distance, lossless ? 1 : 0, effort,
                          reinterpret_cast<const uint8_t *>(icc), static_cast<size_t>(iccLen),
                          reinterpret_cast<const uint8_t *>(exif), static_cast<size_t>(exifLen), &outLen);

    if (exif) env->ReleaseByteArrayElements(jExif, exif, JNI_ABORT);
    if (icc) env->ReleaseByteArrayElements(jIcc, icc, JNI_ABORT);
    env->ReleaseByteArrayElements(jRgb, rgb, JNI_ABORT);

    if (!res || outLen == 0 || outLen > INT32_MAX) { free(res); return nullptr; }
    jbyteArray out = env->NewByteArray(static_cast<jsize>(outLen));
    if (out) env->SetByteArrayRegion(out, 0, static_cast<jsize>(outLen), reinterpret_cast<const jbyte *>(res));
    free(res);
    return out;
}

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeInflate(JNIEnv *env, jclass, jbyteArray jData) {
    if (!jData) return nullptr;
    jsize n = env->GetArrayLength(jData);
    jbyte *b = env->GetByteArrayElements(jData, nullptr);
    size_t outLen = 0;
    uint8_t *res = nr_inflate(reinterpret_cast<const uint8_t *>(b), static_cast<size_t>(n), &outLen);
    env->ReleaseByteArrayElements(jData, b, JNI_ABORT);
    if (!res) return nullptr;
    jbyteArray out = env->NewByteArray(static_cast<jsize>(outLen));
    if (out && outLen > 0) env->SetByteArrayRegion(out, 0, static_cast<jsize>(outLen), reinterpret_cast<const jbyte *>(res));
    free(res);
    return out;
}

// ---- Lua & Virtual FS ----
JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeSetRoot(JNIEnv *env, jclass, jstring jRoot) {
    const char *s = env->GetStringUTFChars(jRoot, nullptr);
    snprintf(nr_root, sizeof(nr_root), "%s", s);
    env->ReleaseStringUTFChars(jRoot, s);
}

JNIEXPORT jstring JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeReal(JNIEnv *env, jclass, jstring jPath) {
    const char *s = env->GetStringUTFChars(jPath, nullptr);
    char out[2200];
    int ok = nr_real(s, out);
    env->ReleaseStringUTFChars(jPath, s);
    return ok ? env->NewStringUTF(out) : nullptr;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeLuaOpen(JNIEnv *env, jclass, jobject hostObj) {
    if (g_luaHostObj) { env->DeleteGlobalRef(g_luaHostObj); g_luaHostObj = nullptr; }
    g_luaHostObj = env->NewGlobalRef(hostObj);
    jclass cls = env->GetObjectClass(hostObj);
    g_luaHostMethod = env->GetMethodID(cls, "hostCall", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
    env->DeleteLocalRef(cls);
    nr_lua_open(jniLuaHost);
}

JNIEXPORT jstring JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeLuaEval(JNIEnv *env, jclass, jstring jSrc) {
    const char *s = env->GetStringUTFChars(jSrc, nullptr);
    const char *res = nr_lua_eval(s);
    env->ReleaseStringUTFChars(jSrc, s);
    return env->NewStringUTF(res ? res : "-");
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeLuaClose(JNIEnv *env, jclass) {
    nr_lua_close();
    if (g_luaHostObj) { env->DeleteGlobalRef(g_luaHostObj); g_luaHostObj = nullptr; }
}

// ---- ImageMagick ----
JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeMagickStart(JNIEnv *, jclass) {
    nr_magick_start();
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeMagickRun(JNIEnv *env, jclass, jobjectArray jArgs) {
    jsize n = env->GetArrayLength(jArgs);
    std::vector<char *> argv(static_cast<size_t>(n) + 1, nullptr);
    for (jsize i = 0; i < n; i++) {
        auto s = static_cast<jstring>(env->GetObjectArrayElement(jArgs, i));
        const char *utf = env->GetStringUTFChars(s, nullptr);
        argv[i] = strdup(utf);
        env->ReleaseStringUTFChars(s, utf);
        env->DeleteLocalRef(s);
    }
    char *err = nullptr;
    int code = nr_magick(n, argv.data(), &err);
    for (jsize i = 0; i < n; i++) free(argv[i]);

    jclass objCls = env->FindClass("java/lang/Object");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intVal = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jobjectArray out = env->NewObjectArray(2, objCls, nullptr);
    env->SetObjectArrayElement(out, 0, env->CallStaticObjectMethod(intCls, intVal, code));
    if (err) {
        jstring jErr = env->NewStringUTF(err);
        env->SetObjectArrayElement(out, 1, jErr);
        env->DeleteLocalRef(jErr);
        free(err);
    }
    env->DeleteLocalRef(intCls);
    env->DeleteLocalRef(objCls);
    return out;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeMagickForget(JNIEnv *env, jclass, jstring jKey) {
    const char *s = env->GetStringUTFChars(jKey, nullptr);
    nr_magick_forget(s);
    env->ReleaseStringUTFChars(jKey, s);
}

// ---- Net (net.c) ----
JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetStart(JNIEnv *env, jclass, jstring jData, jstring jServer, jint local) {
    const char *d = env->GetStringUTFChars(jData, nullptr);
    const char *s = env->GetStringUTFChars(jServer, nullptr);
    int r = nr_net_start(d, s, local);
    env->ReleaseStringUTFChars(jServer, s);
    env->ReleaseStringUTFChars(jData, d);
    return r;
}

JNIEXPORT jstring JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetServer(JNIEnv *env, jclass) {
    const char *s = nr_net_server();
    return env->NewStringUTF(s ? s : "");
}

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetSet(JNIEnv *env, jclass, jstring jAddr) {
    const char *s = env->GetStringUTFChars(jAddr, nullptr);
    int r = nr_net_set(s);
    env->ReleaseStringUTFChars(jAddr, s);
    return r;
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeCalDir(JNIEnv *env, jclass, jstring dir) { const char *d = env->GetStringUTFChars(dir, nullptr); if (d) { nr_cal_dir(d); env->ReleaseStringUTFChars(dir, d); } }
JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetOffline(JNIEnv *, jclass, jint on) { nr_net_offline(on); }
JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetIsOffline(JNIEnv *, jclass) { return nr_net_is_offline(); }

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetCached(JNIEnv *env, jclass, jstring jPath) {
    const char *s = env->GetStringUTFChars(jPath, nullptr);
    int r = nr_net_cached(s);
    env->ReleaseStringUTFChars(jPath, s);
    return r;
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetGet(JNIEnv *env, jclass, jstring jPath) {
    const char *s = env->GetStringUTFChars(jPath, nullptr);
    NRReply r = nr_net_get(s);
    env->ReleaseStringUTFChars(jPath, s);
    return makeReply(env, r);
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetState(JNIEnv *env, jclass) {
    return makeReply(env, nr_net_state());
}

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetLater(JNIEnv *env, jclass, jstring jPath, jstring jKey, jbyteArray jBody) {
    const char *p = env->GetStringUTFChars(jPath, nullptr);
    const char *k = env->GetStringUTFChars(jKey, nullptr);
    jsize n = jBody ? env->GetArrayLength(jBody) : 0;
    jbyte *b = (jBody && n > 0) ? env->GetByteArrayElements(jBody, nullptr) : nullptr;
    int ok = nr_net_later(p, k, reinterpret_cast<const char *>(b), static_cast<size_t>(n));
    if (b) env->ReleaseByteArrayElements(jBody, b, JNI_ABORT);
    env->ReleaseStringUTFChars(jKey, k);
    env->ReleaseStringUTFChars(jPath, p);
    return ok;
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetPost(JNIEnv *env, jclass, jstring jPath, jbyteArray jBody) {
    const char *p = env->GetStringUTFChars(jPath, nullptr);
    jsize n = jBody ? env->GetArrayLength(jBody) : 0;
    jbyte *b = (jBody && n > 0) ? env->GetByteArrayElements(jBody, nullptr) : nullptr;
    NRReply r = nr_net_post(p, reinterpret_cast<const char *>(b), static_cast<size_t>(n));
    if (b) env->ReleaseByteArrayElements(jBody, b, JNI_ABORT);
    env->ReleaseStringUTFChars(jPath, p);
    return makeReply(env, r);
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeNetFlush(JNIEnv *, jclass) { nr_net_flush(); }

// ---- Zero-copy OpenGL ES 3.2 Texture Upload (Mali-G78 MP20) ----
JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeGlUploadHalfFloatTex(JNIEnv *, jclass, jint texId, jlong picPtr, jint w, jint h) {
    if (!picPtr || texId <= 0 || w <= 0 || h <= 0) return;
    glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(texId));
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, w, h, 0, GL_RGBA, GL_HALF_FLOAT, reinterpret_cast<const void *>(picPtr));
    glGenerateMipmap(GL_TEXTURE_2D);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeGlUpload3DLutTex(JNIEnv *env, jclass, jint texId, jfloatArray jRgb, jint w, jint h, jint d, jboolean repeatY) {
    if (!jRgb || texId <= 0 || w <= 0 || h <= 0 || d <= 0) return;
    const size_t available = static_cast<size_t>(env->GetArrayLength(jRgb)) / 3;
    if (static_cast<size_t>(w) > available / h / d) return;
    size_t count = static_cast<size_t>(w) * h * d;
    jfloat *src = env->GetFloatArrayElements(jRgb, nullptr);
    if (!src) return;
    glBindTexture(GL_TEXTURE_3D, static_cast<GLuint>(texId));
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    // Half floats: every OpenGL ES 3.0 device can filter them, the 16-bit integers of GL_EXT_texture_norm16 are optional
    // and gain at most 1/4096, a sixteenth of one step of the screen.
    std::vector<float> rgba(count * 4, 1.0f);
    for (size_t i = 0; i < count; i++) std::memcpy(&rgba[4 * i], src + 3 * i, 3 * sizeof(float));
    env->ReleaseFloatArrayElements(jRgb, src, JNI_ABORT);
    while (glGetError() != GL_NO_ERROR) {}
    glTexImage3D(GL_TEXTURE_3D, 0, GL_RGBA16F, w, h, d, 0, GL_RGBA, GL_FLOAT, rgba.data());
    if (GLenum err = glGetError()) __android_log_print(ANDROID_LOG_ERROR, "Negatives", "colour table %dx%dx%d: OpenGL error 0x%x", w, h, d, err);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_T, repeatY ? GL_REPEAT : GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_R, GL_CLAMP_TO_EDGE);
}

// ---- Film Lab 2 (film.c) ----
JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmScanSize(JNIEnv *, jclass) { return sizeof(NFScan); }

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmScan(JNIEnv *env, jclass, jlong ptr, jint w, jint h, jfloatArray jCrop) {
    if (!ptr || w <= 0 || h <= 0) return nullptr;
    float crop[4];
    if (jCrop) env->GetFloatArrayRegion(jCrop, 0, 4, crop);
    auto s = std::make_unique<NFScan>();
    std::memset(s.get(), 0, sizeof(NFScan));
    nf_scan(reinterpret_cast<const uint16_t *>(ptr), w, h, jCrop ? crop : nullptr, s.get());
    jbyteArray out = env->NewByteArray(sizeof(NFScan));
    if (out) env->SetByteArrayRegion(out, 0, sizeof(NFScan), reinterpret_cast<const jbyte *>(s.get()));
    return out;
}

/* one row of NF_VALUES numbers per scan; null when a scan is not one of ours. jRolls (may be null): gets the roll of film each photo is on.
   jTimes (may be null): when each was scanned, in seconds, 0 for not known */
JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmLearn(JNIEnv *env, jclass, jobjectArray jScans, jintArray jCameras, jdoubleArray jKnown, jintArray jRolls, jdoubleArray jTimes) {
    const jsize n = env->GetArrayLength(jScans);
    if (n <= 0 || env->GetArrayLength(jCameras) != n) return nullptr;
    std::vector<NFScan> scans(n);
    std::vector<int> cameras(n);
    for (jsize i = 0; i < n; i++) {
        auto b = static_cast<jbyteArray>(env->GetObjectArrayElement(jScans, i));
        if (!b || env->GetArrayLength(b) != static_cast<jsize>(sizeof(NFScan))) return nullptr;
        env->GetByteArrayRegion(b, 0, sizeof(NFScan), reinterpret_cast<jbyte *>(&scans[i]));
        env->DeleteLocalRef(b);
    }
    env->GetIntArrayRegion(jCameras, 0, n, cameras.data());
    std::vector<NFPhoto> photos(n);
    std::vector<NFPhoto> known;
    if (jKnown) {
        std::vector<double> k(static_cast<size_t>(env->GetArrayLength(jKnown)));
        env->GetDoubleArrayRegion(jKnown, 0, static_cast<jsize>(k.size()), k.data());
        NFPhoto p;
        for (size_t i = 0; i + NF_VALUES <= k.size(); i += NF_VALUES) if (nf_load(k.data() + i, NF_VALUES, &p)) known.push_back(p);
    }
    std::vector<int> film(n);
    std::vector<double> times;
    if (jTimes && env->GetArrayLength(jTimes) == n) { times.resize(n); env->GetDoubleArrayRegion(jTimes, 0, n, times.data()); }
    nf_film_timed(scans.data(), cameras.data(), times.empty() ? nullptr : times.data(), n, known.data(), static_cast<int>(known.size()), photos.data(), film.data());
    if (jRolls && env->GetArrayLength(jRolls) == n) {
        env->SetIntArrayRegion(jRolls, 0, n, film.data());
    }
    std::vector<double> v(static_cast<size_t>(n) * NF_VALUES);
    for (jsize i = 0; i < n; i++) nf_save(&photos[i], v.data() + static_cast<size_t>(i) * NF_VALUES);
    jdoubleArray out = env->NewDoubleArray(n * NF_VALUES);
    if (out) env->SetDoubleArrayRegion(out, 0, n * NF_VALUES, v.data());
    return out;
}

// ---- What the app works out by itself (orient.c) ----
/* The weights stay in the app package and are read from there, about 22 MB. Opened once and never closed */
JNIEXPORT jlong JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeOrientOpen(JNIEnv *env, jclass, jobject jAssets) {
    AAssetManager *m = AAssetManager_fromJava(env, env->NewGlobalRef(jAssets)); // the reference keeps the package open
    AAsset *a = m ? AAssetManager_open(m, "orient.bin", AASSET_MODE_BUFFER) : nullptr;
    const void *data = a ? AAsset_getBuffer(a) : nullptr;
    NOrient *o = data ? no_open(data, static_cast<size_t>(AAsset_getLength64(a))) : nullptr;
    if (!o && a) AAsset_close(a);
    return reinterpret_cast<jlong>(o);
}

/* rgba: a clear positive. Four natural logs: how likely each number of quarter turns to the right is */
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeOrientLook(JNIEnv *env, jclass, jlong net, jbyteArray jRgba, jint w, jint h) {
    if (!net || w <= 0 || h <= 0 || env->GetArrayLength(jRgba) != static_cast<jlong>(w) * h * 4) return nullptr;
    jbyte *px = env->GetByteArrayElements(jRgba, nullptr);
    if (!px) return nullptr;
    float l[4];
    const int ok = no_look(reinterpret_cast<const NOrient *>(net), reinterpret_cast<const uint8_t *>(px), w, h, 4, l);
    env->ReleaseByteArrayElements(jRgba, px, JNI_ABORT);
    jfloatArray out = ok ? env->NewFloatArray(4) : nullptr;
    if (out) env->SetFloatArrayRegion(out, 0, 4, l);
    return out;
}

JNIEXPORT jbyteArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeOrientRoll(JNIEnv *env, jclass, jfloatArray jLogs, jbyteArray jHand) {
    const jsize n = env->GetArrayLength(jHand);
    if (n <= 0 || env->GetArrayLength(jLogs) != 4 * n) return nullptr;
    std::vector<float> logs(4 * static_cast<size_t>(n));
    std::vector<uint8_t> hand(n), rot(n);
    env->GetFloatArrayRegion(jLogs, 0, 4 * n, logs.data());
    env->GetByteArrayRegion(jHand, 0, n, reinterpret_cast<jbyte *>(hand.data()));
    if (!no_roll(n, logs.data(), hand.data(), rot.data(), nullptr)) return nullptr;
    jbyteArray out = env->NewByteArray(n);
    if (out) env->SetByteArrayRegion(out, 0, n, reinterpret_cast<const jbyte *>(rot.data()));
    return out;
}

/* turns the pixels of a negative into a clear positive, in place; gives the picture inside the film's edges */
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativePositive(JNIEnv *env, jclass, jbyteArray jRgba, jint w, jint h) {
    if (w <= 0 || h <= 0 || env->GetArrayLength(jRgba) != static_cast<jlong>(w) * h * 4) return nullptr;
    jbyte *px = env->GetByteArrayElements(jRgba, nullptr);
    if (!px) return nullptr;
    float box[4];
    no_positive(reinterpret_cast<const uint8_t *>(px), w, h, 4, reinterpret_cast<uint8_t *>(px), box);
    env->ReleaseByteArrayElements(jRgba, px, 0);
    jfloatArray out = env->NewFloatArray(4);
    if (out) env->SetFloatArrayRegion(out, 0, 4, box);
    return out;
}

JNIEXPORT jint JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeTouched(JNIEnv *env, jclass, jstring jSettings, jdouble temperature, jdouble tint) {
    const char *s = env->GetStringUTFChars(jSettings, nullptr);
    if (!s) return 0;
    const int r = no_touched(s, temperature, tint);
    env->ReleaseStringUTFChars(jSettings, s);
    return r;
}

/* the film (0, 1, 2...) each photo is on, from what was measured and what the user said */
JNIEXPORT jintArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmParts(JNIEnv *env, jclass, jintArray jFilm, jbyteArray jMark) {
    const jsize n = env->GetArrayLength(jFilm);
    if (n <= 0 || env->GetArrayLength(jMark) != n) return nullptr;
    std::vector<int> film(n), part(n);
    std::vector<uint8_t> mark(n);
    env->GetIntArrayRegion(jFilm, 0, n, film.data());
    env->GetByteArrayRegion(jMark, 0, n, reinterpret_cast<jbyte *>(mark.data()));
    no_films(n, film.data(), mark.data(), part.data());
    jintArray out = env->NewIntArray(n);
    if (out) env->SetIntArrayRegion(out, 0, n, part.data());
    return out;
}

static jdoubleArray saveFilm(JNIEnv *env, const NFPhoto &p) {
    double v[NF_VALUES];
    nf_save(&p, v);
    jdoubleArray out = env->NewDoubleArray(NF_VALUES);
    if (out) env->SetDoubleArrayRegion(out, 0, NF_VALUES, v);
    return out;
}

JNIEXPORT jobjectArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmStyles(JNIEnv *env, jclass, jboolean bw) {
    jobjectArray out = env->NewObjectArray(NF_STYLES, env->FindClass("java/lang/String"), nullptr);
    for (int i = 0; out && i < NF_STYLES; i++) env->SetObjectArrayElement(out, i, env->NewStringUTF(nf_style_name(bw, i)));
    return out;
}

JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmStyle(JNIEnv *env, jclass, jdoubleArray jValues, jint i) {
    NFPhoto p;
    if (!loadFilm(env, jValues, p)) return nullptr;
    nf_style(&p, i);
    return saveFilm(env, p);
}

JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmRenew(JNIEnv *env, jclass, jdoubleArray jValues) {
    NFPhoto p;
    if (!loadFilm(env, jValues, p)) return nullptr;
    nf_renew(&p);
    return saveFilm(env, p);
}

JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmMatch(JNIEnv *env, jclass, jdoubleArray jValues, jdoubleArray jFrom) {
    NFPhoto p, q;
    if (!loadFilm(env, jValues, p) || !loadFilm(env, jFrom, q)) return nullptr;
    nf_match(&p, &q);
    return saveFilm(env, p);
}

JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmBake(JNIEnv *env, jclass, jdoubleArray jValues, jstring jTools, jint n, jfloatArray jGain) {
    NFPhoto p;
    if (n < 2 || n > 128 || !loadFilm(env, jValues, p)) return nullptr;
    loadTools(env, jTools, p);
    float gain[3];
    std::vector<float> lut(3 * static_cast<size_t>(n) * n * n);
    nf_bake(&p, n, gain, nullptr, lut.data());
    env->SetFloatArrayRegion(jGain, 0, 3, gain);
    jfloatArray out = env->NewFloatArray(static_cast<jsize>(lut.size()));
    if (out) env->SetFloatArrayRegion(out, 0, static_cast<jsize>(lut.size()), lut.data());
    return out;
}

JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmCurve(JNIEnv *env, jclass) {
    std::vector<float> c(NR_T);
    nf_bake(nullptr, 0, nullptr, c.data(), nullptr);
    jfloatArray out = env->NewFloatArray(NR_T);
    if (out) env->SetFloatArrayRegion(out, 0, NR_T, c.data());
    return out;
}

JNIEXPORT jdoubleArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFilmGrey(JNIEnv *env, jclass, jdoubleArray jValues, jfloatArray jDensity) {
    NFPhoto p;
    float d[3];
    if (!loadFilm(env, jValues, p)) return nullptr;
    env->GetFloatArrayRegion(jDensity, 0, 3, d);
    nf_grey(&p, d);
    double v[NF_VALUES];
    nf_save(&p, v);
    jdoubleArray out = env->NewDoubleArray(NF_VALUES);
    if (out) env->SetDoubleArrayRegion(out, 0, NF_VALUES, v);
    return out;
}

// ---- The tools of 4.0 (native/c/tools.c, used through Film.kt) ----
/** One curve as it is used: n heights from left to right. Without n: only whether the text can be read. */
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeToolsCurve(JNIEnv *env, jclass, jstring jTools, jint which, jint n) {
    NFPhoto p{};
    if (!loadTools(env, jTools, p) || n < 0 || n > 4096) return nullptr;
    std::vector<float> y(static_cast<size_t>(n));
    for (int i = 0; i < n; i++) y[i] = nf_curve(&p.tools, which, n > 1 ? float(i) / (n - 1) : 0.f);
    jfloatArray out = env->NewFloatArray(n);
    if (out && n) env->SetFloatArrayRegion(out, 0, n, y.data());
    return out;
}

/** The numbers of native.h the shader needs, so both renderers use the same ones. */
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFinishConstants(JNIEnv *env, jclass) {
    const float c[6] = {NR_FLAT, NR_CONTOUR, NR_CLUMP, NR_THIN, NR_THIN_DENSE, NR_THIN_CLEAR};
    jfloatArray out = env->NewFloatArray(6);
    if (out) env->SetFloatArrayRegion(out, 0, 6, c);
    return out;
}

JNIEXPORT jlong JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFinish(JNIEnv *env, jclass, jdoubleArray jValues, jstring jTools, jlong picPtr, jint w, jint h, jfloatArray jCrop) {
    NFPhoto p;
    if (!picPtr || w <= 0 || h <= 0 || !loadFilm(env, jValues, p) || !loadTools(env, jTools, p)) return 0;
    float crop[4];
    env->GetFloatArrayRegion(jCrop, 0, 4, crop);
    return reinterpret_cast<jlong>(nf_finish(&p, reinterpret_cast<const uint16_t *>(picPtr), w, h, crop));
}

JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFinishFree(JNIEnv *, jclass, jlong finish) {
    if (finish) nr_finish_free(reinterpret_cast<NRFinish *>(finish));
}

JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeFinishInfo(JNIEnv *env, jclass, jlong finish) {
    if (!finish) return nullptr;
    const NRFinish &f = *reinterpret_cast<const NRFinish *>(finish);
    const float v[12] = {f.light ? 1.f : 0.f, f.base ? 1.f : 0.f, f.grey[0], f.grey[1], f.grey[2], f.clarity, f.mask, f.middle, f.sharp, f.grain, f.even, f.radius};
    jfloatArray out = env->NewFloatArray(12);
    if (out) env->SetFloatArrayRegion(out, 0, 12, v);
    return out;
}

/** On the drawing thread: the two maps as textures, half floats because every device can filter those. */
JNIEXPORT void JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeGlUploadFinish(JNIEnv *, jclass, jlong finish, jint lightTex, jint baseTex) {
    const auto *f = reinterpret_cast<const NRFinish *>(finish);
    auto put = [](GLuint id, const float *v, int w, int h, int n) {
        const float none[4] = {0, 0, 0, 0};
        std::vector<float> a;
        if (v && w > 0 && h > 0) {
            a.assign(static_cast<size_t>(w) * h * 4, 0.f);
            for (size_t i = 0; i < static_cast<size_t>(w) * h; i++) for (int c = 0; c < n; c++) a[4 * i + c] = v[n * i + c];
        } else { w = h = 1; a.assign(none, none + 4); }
        glBindTexture(GL_TEXTURE_2D, id);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, w, h, 0, GL_RGBA, GL_FLOAT, a.data());
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    };
    put(static_cast<GLuint>(lightTex), f ? f->light : nullptr, f ? f->w : 0, f ? f->h : 0, 3);
    put(static_cast<GLuint>(baseTex), f ? f->base : nullptr, f ? f->bw : 0, f ? f->bh : 0, 2);
}

/** Shares of all pixels: 256 each for red, green, blue and brightness, then pure black and pure white in each colour. */
JNIEXPORT jfloatArray JNICALL Java_local_lrhost_negatives_engine_NativeBridge_nativeHistogram(
    JNIEnv *env, jclass, jlong picPtr, jint w, jint h, jfloatArray jCrop, jfloatArray jSpaceM, jint spaceCurve, jlong finish,
    jfloatArray scalars, jintArray ints,
    jfloatArray curve, jfloatArray main, jfloatArray r, jfloatArray g, jfloatArray b, jfloatArray hsv, jfloatArray lut) {
    if (!picPtr || w <= 0 || h <= 0) return nullptr;
    PlanScope ps(env, scalars, ints, curve, main, r, g, b, hsv, lut);
    ps.plan.fin = reinterpret_cast<const NRFinish *>(finish);
    float crop[4], m[9];
    env->GetFloatArrayRegion(jCrop, 0, 4, crop);
    env->GetFloatArrayRegion(jSpaceM, 0, 9, m);
    std::vector<unsigned> n(1024, 0u);
    unsigned clip[6] = {0, 0, 0, 0, 0, 0};
    const int all = nr_histogram(&ps.plan, reinterpret_cast<const uint16_t *>(picPtr), w, h, crop, m, spaceCurve, n.data(), clip);
    if (all <= 0) return nullptr;
    std::vector<float> v(1030);
    for (int i = 0; i < 1024; i++) v[i] = float(n[i]) / all;
    for (int i = 0; i < 6; i++) v[1024 + i] = float(clip[i]) / all;
    jfloatArray out = env->NewFloatArray(1030);
    if (out) env->SetFloatArrayRegion(out, 0, 1030, v.data());
    return out;
}

} // extern "C"
