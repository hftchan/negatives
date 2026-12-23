// The iPhone app around the page: file and photo pickers, share sheet, and time to finish work while another app is in front.
// Built on Linux without Apple's SDK, so the few system classes used are declared here.
#include <dispatch/dispatch.h>
#include <objc/NSObject.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include "core.h"
typedef double CGFloat; typedef struct { CGFloat x, y, w, h; } CGRect;
@class NSString, NSArray, NSDictionary, NSURL, NSError, UIView, UIViewController, UIColor, NSTimer;
@protocol NSCopying @end
@interface NSString : NSObject <NSCopying> + (instancetype)stringWithFormat:(NSString *)f, ...; + (instancetype)stringWithUTF8String:(const char *)s; - (const char *)UTF8String; - (NSString *)stringByAppendingPathComponent:(NSString *)s; - (NSString *)lastPathComponent; - (NSString *)stringByDeletingPathExtension; - (NSString *)pathExtension; - (NSString *)stringByAppendingString:(NSString *)s; - (BOOL)isEqualToString:(NSString *)s; - (BOOL)hasPrefix:(NSString *)s; - (NSString *)stringByReplacingOccurrencesOfString:(NSString *)a withString:(NSString *)b; @end
@interface NSMutableString : NSString + (instancetype)stringWithString:(NSString *)s; - (void)appendFormat:(NSString *)f, ...; - (void)appendString:(NSString *)s; @end
@interface NSConstantString : NSString @end
@interface NSArray : NSObject + (instancetype)arrayWithObject:(id)o; + (instancetype)array; - (NSUInteger)count; - (id)objectAtIndex:(NSUInteger)i; @end
@interface NSMutableArray : NSArray - (void)addObject:(id)o; @end
@interface NSDictionary : NSObject - (id)objectForKey:(id)k; @end
@interface NSNumber : NSObject - (BOOL)boolValue; - (int)intValue; @end
@interface UIDevice : NSObject + (UIDevice *)currentDevice; - (void)setBatteryMonitoringEnabled:(BOOL)b; - (float)batteryLevel; @end
@interface NSData : NSObject + (instancetype)dataWithBytes:(const void *)b length:(NSUInteger)n; - (BOOL)writeToFile:(NSString *)f atomically:(BOOL)a; @end
@interface NSURL : NSObject + (instancetype)URLWithString:(NSString *)s; + (instancetype)fileURLWithPath:(NSString *)s; - (NSString *)path; - (NSString *)absoluteString; - (NSString *)host; - (NSString *)scheme; - (NSString *)lastPathComponent; - (BOOL)startAccessingSecurityScopedResource; - (void)stopAccessingSecurityScopedResource; @end
@interface NSURLRequest : NSObject + (instancetype)requestWithURL:(NSURL *)u; - (NSURL *)URL; @end
@interface NSBundle : NSObject + (NSBundle *)mainBundle; - (NSString *)pathForResource:(NSString *)n ofType:(NSString *)t; - (id)objectForInfoDictionaryKey:(NSString *)k; @end
@interface NSFileManager : NSObject + (NSFileManager *)defaultManager; - (BOOL)createDirectoryAtPath:(NSString *)p withIntermediateDirectories:(BOOL)i attributes:(id)a error:(NSError **)e; - (BOOL)moveItemAtPath:(NSString *)a toPath:(NSString *)b error:(NSError **)e; - (BOOL)copyItemAtPath:(NSString *)a toPath:(NSString *)b error:(NSError **)e; - (BOOL)removeItemAtPath:(NSString *)a error:(NSError **)e; - (BOOL)fileExistsAtPath:(NSString *)p; @end
@interface NSNotification : NSObject - (NSDictionary *)userInfo; - (id)object; @end
@interface NSProcessInfo : NSObject + (NSProcessInfo *)processInfo; - (NSUInteger)activeProcessorCount; - (unsigned long long)physicalMemory; - (NSInteger)thermalState; - (BOOL)isLowPowerModeEnabled; @end
@interface UIWindowScene : NSObject @end
@interface NSNotificationCenter : NSObject + (NSNotificationCenter *)defaultCenter; - (void)addObserver:(id)o selector:(SEL)s name:(NSString *)n object:(id)x; @end
@interface NSTimer : NSObject + (NSTimer *)scheduledTimerWithTimeInterval:(double)t target:(id)o selector:(SEL)s userInfo:(id)u repeats:(BOOL)r; @end
@interface NSItemProvider : NSObject - (NSArray *)registeredTypeIdentifiers; - (NSString *)suggestedName; - (id)loadFileRepresentationForTypeIdentifier:(NSString *)t completionHandler:(void (^)(NSURL *, NSError *))f; @end
@interface UTType : NSObject + (UTType *)typeWithIdentifier:(NSString *)s; - (BOOL)conformsToType:(UTType *)t; @end
@interface UIColor : NSObject + (UIColor *)colorWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a; @end
@interface UIScreen : NSObject + (UIScreen *)mainScreen; - (CGRect)bounds; @end
@interface UIResponder : NSObject @end
@interface UIView : UIResponder - (instancetype)initWithFrame:(CGRect)f; - (CGRect)bounds; - (void)setFrame:(CGRect)f; - (void)setBackgroundColor:(UIColor *)c; - (void)setAutoresizingMask:(NSUInteger)m; - (void)addSubview:(UIView *)v; - (void)setOpaque:(BOOL)o; @end
@interface UIScrollView : UIView - (void)setBounces:(BOOL)b; - (void)setContentInsetAdjustmentBehavior:(NSInteger)n; - (void)setBackgroundColor:(UIColor *)c; @end
@interface UIPopoverPresentationController : NSObject - (void)setSourceView:(UIView *)v; - (void)setSourceRect:(CGRect)r; @end
@interface UIViewController : UIResponder - (UIView *)view; - (void)presentViewController:(UIViewController *)v animated:(BOOL)a completion:(void (^)(void))f; - (void)dismissViewControllerAnimated:(BOOL)a completion:(void (^)(void))f; - (UIViewController *)presentedViewController; - (UIPopoverPresentationController *)popoverPresentationController; @end
@interface UIWindow : UIView - (void)setRootViewController:(UIViewController *)v; - (void)makeKeyAndVisible; - (id)windowScene; - (void)setWindowScene:(id)s; @end
@interface UIApplication : UIResponder + (UIApplication *)sharedApplication; - (NSUInteger)beginBackgroundTaskWithExpirationHandler:(void (^)(void))f; - (void)endBackgroundTask:(NSUInteger)t; - (void)setIdleTimerDisabled:(BOOL)b; - (NSInteger)applicationState; - (void)openURL:(NSURL *)u options:(NSDictionary *)o completionHandler:(void (^)(BOOL))f; @end
@interface UIDocumentPickerViewController : UIViewController - (instancetype)initForOpeningContentTypes:(NSArray *)t asCopy:(BOOL)c; - (instancetype)initForExportingURLs:(NSArray *)u asCopy:(BOOL)c; - (void)setDelegate:(id)d; - (void)setAllowsMultipleSelection:(BOOL)b; @end
@interface UIActivityViewController : UIViewController - (instancetype)initWithActivityItems:(NSArray *)i applicationActivities:(NSArray *)a; - (void)setCompletionWithItemsHandler:(void (^)(NSString *, BOOL, NSArray *, NSError *))f; @end
@interface PHPickerConfiguration : NSObject - (void)setSelectionLimit:(NSInteger)n; - (void)setPreferredAssetRepresentationMode:(NSInteger)n; @end
@interface PHPickerViewController : UIViewController - (instancetype)initWithConfiguration:(PHPickerConfiguration *)c; @end
@interface PHPickerResult : NSObject - (NSItemProvider *)itemProvider; @end
@interface AVAudioSession : NSObject + (AVAudioSession *)sharedInstance; - (BOOL)setCategory:(NSString *)c withOptions:(NSUInteger)o error:(NSError **)e; - (BOOL)setActive:(BOOL)a error:(NSError **)e; @end
@interface AVAudioPlayer : NSObject - (instancetype)initWithData:(NSData *)d error:(NSError **)e; - (void)setNumberOfLoops:(NSInteger)n; - (BOOL)play; - (void)pause; @end
@interface WKUserContentController : NSObject - (void)addScriptMessageHandler:(id)h name:(NSString *)n; @end
@interface WKPreferences : NSObject - (void)setInactiveSchedulingPolicy:(NSInteger)n; @end
@interface WKWebsiteDataStore : NSObject + (WKWebsiteDataStore *)nonPersistentDataStore; @end
@interface WKWebViewConfiguration : NSObject - (WKUserContentController *)userContentController; - (WKPreferences *)preferences; - (void)setWebsiteDataStore:(WKWebsiteDataStore *)s; @end
@interface WKWebView : UIView - (instancetype)initWithFrame:(CGRect)f configuration:(WKWebViewConfiguration *)c; - (id)loadRequest:(NSURLRequest *)r; - (UIScrollView *)scrollView; - (void)setNavigationDelegate:(id)d; - (void)evaluateJavaScript:(NSString *)s completionHandler:(void (^)(id, NSError *))f; - (void)setInspectable:(BOOL)b; - (void)takeSnapshotWithConfiguration:(id)c completionHandler:(void (^)(id, NSError *))f; - (void)callAsyncJavaScript:(NSString *)s arguments:(NSDictionary *)a inFrame:(id)f inContentWorld:(id)w completionHandler:(void (^)(id, NSError *))h; @end
@interface WKContentWorld : NSObject + (WKContentWorld *)pageWorld; @end
@interface WKScriptMessage : NSObject - (id)body; @end
@interface WKNavigationAction : NSObject - (NSURLRequest *)request; @end
extern int UIApplicationMain(int, char **, NSString *, NSString *); extern NSString *NSHomeDirectory(void);
#define C(x) ((Class)objc_getClass(#x))
static double now(void) { struct timeval t; gettimeofday(&t, 0); return t.tv_sec + t.tv_usec / 1e6; }
/** settings WebKit does not document; skipped when a version of iOS does not have them */
static void tell(id o, const char *sel, BOOL v) { SEL s = sel_registerName(sel); if ([o respondsToSelector:s]) ((void (*)(id, SEL, BOOL))objc_msgSend)(o, s, v); }

@interface NegApp : UIResponder @property(strong) UIWindow *window; @end
@implementation NegApp { UIViewController *root; WKWebView *web; NSString *data, *roll; NSURL *home; AVAudioPlayer *quiet; BOOL busy, low, test; int kills; struct { double t; int state, thermal, page; long long mem; } beat[3600]; int beats; double ping; NSUInteger task; }
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
  data = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Negatives"]; NSFileManager *fm = [C(NSFileManager) defaultManager]; [fm createDirectoryAtPath:data withIntermediateDirectories:YES attributes:nil error:0]; NSBundle *b = [C(NSBundle) mainBundle]; test = core_local = [[b objectForInfoDictionaryKey:@"SelfTest"] boolValue]; if (!test) [fm removeItemAtPath:[data stringByAppendingPathComponent:@"d/out"] error:0];
  NSString *server = [b objectForInfoDictionaryKey:@"MiniPC"]; char tok[33]; for (int i = 0; i < 32; i++) tok[i] = "0123456789abcdef"[arc4random_uniform(16)]; tok[32] = 0;
  int port = core_start([[b pathForResource:@"web" ofType:@"pack"] UTF8String], [data UTF8String], server ? [server UTF8String] : "", tok, test ? 47814 : 47813); home = [C(NSURL) URLWithString:[C(NSString) stringWithFormat:@"http://127.0.0.1:%d/%s/", port, tok]];
  CGRect r = [[C(UIScreen) mainScreen] bounds]; UIColor *dark = [C(UIColor) colorWithRed:.0863 green:.0863 blue:.0863 alpha:1]; self.window = [[C(UIWindow) alloc] initWithFrame:r]; root = [C(UIViewController) new];
  WKWebViewConfiguration *c = [C(WKWebViewConfiguration) new]; [[c userContentController] addScriptMessageHandler:self name:@"neg"]; [c setWebsiteDataStore:[C(WKWebsiteDataStore) nonPersistentDataStore]];
  tell(c, "_setAlwaysRunsAtForegroundPriority:", YES); WKPreferences *p = [c preferences]; if ([p respondsToSelector:@selector(setInactiveSchedulingPolicy:)]) [p setInactiveSchedulingPolicy:2]; /* keep going when not on screen */ tell(p, "_setHiddenPageDOMTimerThrottlingEnabled:", NO); tell(p, "_setPageVisibilityBasedProcessSuppressionEnabled:", NO); [self smooth:p];
  web = [[C(WKWebView) alloc] initWithFrame:r configuration:c]; [web setNavigationDelegate:self]; [web setAutoresizingMask:18]; [web setOpaque:NO]; [web setBackgroundColor:dark]; [[web scrollView] setBackgroundColor:dark]; [[web scrollView] setBounces:NO]; [[web scrollView] setContentInsetAdjustmentBehavior:2]; tell(web, "setInspectable:", YES);
  [[root view] setBackgroundColor:dark]; [web setFrame:[[root view] bounds]]; [[root view] addSubview:web]; [self.window setRootViewController:root]; [self.window makeKeyAndVisible];
  NSNotificationCenter *n = [C(NSNotificationCenter) defaultCenter]; [n addObserver:self selector:@selector(awake:) name:@"UIApplicationWillEnterForegroundNotification" object:nil]; [n addObserver:self selector:@selector(leaving:) name:@"UIApplicationDidEnterBackgroundNotification" object:nil]; [n addObserver:self selector:@selector(interrupted:) name:@"AVAudioSessionInterruptionNotification" object:nil];
  [C(NSTimer) scheduledTimerWithTimeInterval:15 target:self selector:@selector(watch:) userInfo:nil repeats:YES]; [n addObserver:self selector:@selector(scene:) name:@"UISceneWillConnectNotification" object:nil]; [n addObserver:self selector:@selector(scene:) name:@"UISceneDidActivateNotification" object:nil]; if (test) { [C(NSTimer) scheduledTimerWithTimeInterval:1 target:self selector:@selector(beat:) userInfo:nil repeats:YES]; [[C(UIApplication) sharedApplication] setIdleTimerDisabled:YES]; } [self open]; return YES; }
/** newer versions of iOS give every window a scene; one without it stays black */
- (void)scene:(NSNotification *)n { id s = [n object]; if ([self.window respondsToSelector:@selector(windowScene)] && ![self.window windowScene] && [s isKindOfClass:C(UIWindowScene)]) { [self.window setWindowScene:s]; [self.window setFrame:[[C(UIScreen) mainScreen] bounds]]; [self.window makeKeyAndVisible]; } }
/** the page is told what this iPhone has: cores, memory, and whether it was stopped before */
- (void)open { NSProcessInfo *i = [C(NSProcessInfo) processInfo]; [web loadRequest:[C(NSURLRequest) requestWithURL:[C(NSURL) URLWithString:[C(NSString) stringWithFormat:@"%@?%d#%d,%d,%d,%d,%d", [home absoluteString], (int)now(), (int)[i activeProcessorCount], (int)([i physicalMemory] >> 30) + 1, low, test, kills]]]]; }
/** let the page draw at the screen's full 120 Hz */
- (void)smooth:(WKPreferences *)p { SEL all = sel_registerName("_features"), set = sel_registerName("_setEnabled:forFeature:"), key = sel_registerName("key"); Class k = C(WKPreferences); if (![k respondsToSelector:all] || ![p respondsToSelector:set]) return; NSArray *l = ((id(*)(id, SEL))objc_msgSend)((id)k, all);
  for (NSUInteger i = 0; i < [l count]; i++) { id f = [l objectAtIndex:i]; if ([f respondsToSelector:key] && [((id(*)(id, SEL))objc_msgSend)(f, key) isEqualToString:@"PreferPageRenderingUpdatesNear60FPSEnabled"]) ((void (*)(id, SEL, BOOL, id))objc_msgSend)(p, set, NO, f); } }
- (void)js:(NSString *)s { [web evaluateJavaScript:s completionHandler:nil]; }
/* ---- what the page asks for ---- */
- (void)userContentController:(id)u didReceiveScriptMessage:(WKScriptMessage *)m { NSDictionary *b = [m body]; if (![b isKindOfClass:C(NSDictionary)]) return; NSString *op = [b objectForKey:@"op"];
  if (test && [op isEqualToString:@"test"]) [self probe:[b objectForKey:@"what"] id:[[b objectForKey:@"id"] intValue] name:[b objectForKey:@"name"]];
  else if ([op isEqualToString:@"busy"]) [self busy:[[b objectForKey:@"on"] boolValue]];
  else if ([op isEqualToString:@"pick"]) { roll = [b objectForKey:@"roll"]; if ([[b objectForKey:@"from"] isEqualToString:@"photos"]) { PHPickerConfiguration *c = [C(PHPickerConfiguration) new]; [c setSelectionLimit:0]; [c setPreferredAssetRepresentationMode:1]; PHPickerViewController *p = [[C(PHPickerViewController) alloc] initWithConfiguration:c]; [(UIDocumentPickerViewController *)p setDelegate:self]; [self show:p]; }
    else { UIDocumentPickerViewController *p = [[C(UIDocumentPickerViewController) alloc] initForOpeningContentTypes:[C(NSArray) arrayWithObject:[C(UTType) typeWithIdentifier:@"public.data"]] asCopy:YES]; [p setAllowsMultipleSelection:YES]; [p setDelegate:self]; [self show:p]; } }
  else if ([op isEqualToString:@"share"] || [op isEqualToString:@"files"]) { NSMutableArray *l = [C(NSMutableArray) array]; NSArray *f = [b objectForKey:@"files"]; for (NSUInteger i = 0; i < [f count]; i++) [l addObject:[C(NSURL) fileURLWithPath:[[data stringByAppendingPathComponent:@"d"] stringByAppendingPathComponent:[f objectAtIndex:i]]]];
    if ([op isEqualToString:@"files"]) { roll = nil; UIDocumentPickerViewController *p = [[C(UIDocumentPickerViewController) alloc] initForExportingURLs:l asCopy:YES]; [p setDelegate:self]; [self show:p]; }
    else { UIActivityViewController *v = [[C(UIActivityViewController) alloc] initWithActivityItems:l applicationActivities:nil]; UIPopoverPresentationController *o = [v popoverPresentationController]; if (o) { CGRect r = [[root view] bounds]; [o setSourceView:[root view]]; [o setSourceRect:(CGRect){r.w / 2, r.h - 40, 1, 1}]; } [self show:v]; } }
  else if ([op isEqualToString:@"url"]) { NSURL *x = [C(NSURL) URLWithString:[b objectForKey:@"url"]]; if ([[x scheme] isEqualToString:@"https"]) [[C(UIApplication) sharedApplication] openURL:x options:[C(NSDictionary) new] completionHandler:nil]; } }
/* ---- self-test build only: what the page cannot see or do by itself ---- */
static long long avail(void) { size_t (*f)(void) = dlsym(RTLD_DEFAULT, "os_proc_available_memory"); return f ? (long long)f() : -1; }
- (int)page { SEL s = sel_registerName("_webProcessState"); return [web respondsToSelector:s] ? (int)((NSInteger (*)(id, SEL))objc_msgSend)(web, s) : -1; }
- (void)beat:(id)t { int k = beats++ % 3600; beat[k].t = now(); beat[k].state = (int)[[C(UIApplication) sharedApplication] applicationState]; beat[k].thermal = (int)[[C(NSProcessInfo) processInfo] thermalState]; beat[k].mem = avail(); beat[k].page = [self page]; }
- (void)probe:(NSString *)what id:(int)n name:(NSString *)name { NSString *r = @"null"; NSProcessInfo *i = [C(NSProcessInfo) processInfo]; UIApplication *a = [C(UIApplication) sharedApplication];
  if ([what isEqualToString:@"info"]) { char m[64] = "", o[64] = ""; size_t z = sizeof m; sysctlbyname("hw.machine", m, &z, 0, 0); z = sizeof o; sysctlbyname("kern.osproductversion", o, &z, 0, 0); UIDevice *d = [C(UIDevice) currentDevice]; [d setBatteryMonitoringEnabled:YES];
    r = [C(NSString) stringWithFormat:@"{\"model\":\"%s\",\"ios\":\"%s\",\"cores\":%d,\"memoryMB\":%lld,\"appMayUseMB\":%lld,\"thermal\":%d,\"lowPower\":%d,\"battery\":%d,\"liveContainer\":%d,\"scene\":%d,\"page\":%d}", m, o, (int)[i activeProcessorCount], (long long)([i physicalMemory] >> 20), avail() >> 20, (int)[i thermalState], [i isLowPowerModeEnabled], (int)([d batteryLevel] * 100), getenv("LC_HOME_PATH") != 0, [self.window respondsToSelector:@selector(windowScene)] && [self.window windowScene], [self page]]; }
  else if ([what isEqualToString:@"beats"]) { NSMutableString *s = [C(NSMutableString) stringWithString:@"["]; int from = beats > 900 ? beats - 900 : 0; for (int k = from; k < beats; k++) { int j = k % 3600; [s appendFormat:@"%s[%.0f,%d,%d,%lld,%d]", k > from ? "," : "", beat[j].t * 1000, beat[j].state, beat[j].thermal, beat[j].mem >> 20, beat[j].page]; } [s appendString:@"]"]; r = s; }
  else if ([what isEqualToString:@"home"]) { SEL s = sel_registerName("suspend"); BOOL can = [a respondsToSelector:s]; r = can ? @"true" : @"false"; if (can) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300000000LL), dispatch_get_main_queue(), ^{ ((void (*)(id, SEL))objc_msgSend)(a, s); }); }
  else if ([what isEqualToString:@"sheet"]) { UIViewController *v = [root presentedViewController]; r = v ? [C(NSString) stringWithFormat:@"\"%s\"", object_getClassName(v)] : @"null"; roll = nil; if (v) [root dismissViewControllerAnimated:NO completion:nil]; }
  else if ([what isEqualToString:@"snap"]) { NSString *f = [[data stringByAppendingPathComponent:@"d/out/test"] stringByAppendingPathComponent:[name lastPathComponent]]; [web takeSnapshotWithConfiguration:nil completionHandler:^(id img, NSError *e) { NSData *(*j)(id, CGFloat) = dlsym(RTLD_DEFAULT, "UIImageJPEGRepresentation"); NSData *d = img && j ? j(img, .7) : nil; [self js:[C(NSString) stringWithFormat:@"window.nat&&nat(%d,%s)", n, [d writeToFile:f atomically:YES] ? "true" : "false"]]; }]; return; }
  [self js:[C(NSString) stringWithFormat:@"window.nat&&nat(%d,%@)", n, r]]; }
- (void)show:(UIViewController *)v { if ([root presentedViewController]) [root dismissViewControllerAnimated:NO completion:^{ [self->root presentViewController:v animated:YES completion:nil]; }]; else [root presentViewController:v animated:YES completion:nil]; }
/* ---- photos coming in: copied into storage under a hidden name first, so the page never sees half a file ---- */
- (BOOL)take:(NSString *)from name:(NSString *)name roll:(NSString *)r move:(BOOL)move { NSFileManager *fm = [C(NSFileManager) defaultManager]; NSString *d = [[data stringByAppendingPathComponent:@"d/raw"] stringByAppendingPathComponent:r]; [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:0]; while ([name hasPrefix:@"."]) name = [name stringByReplacingOccurrencesOfString:@"." withString:@"_"]; NSString *to = [d stringByAppendingPathComponent:name], *part = [d stringByAppendingPathComponent:[@"." stringByAppendingString:name]];
  [fm removeItemAtPath:part error:0]; if (!(move && [fm moveItemAtPath:from toPath:part error:0]) && ![fm copyItemAtPath:from toPath:part error:0]) return NO; for (int i = 2; i < 999; i++) { if (![fm fileExistsAtPath:to]) return [fm moveItemAtPath:part toPath:to error:0]; to = [d stringByAppendingPathComponent:[C(NSString) stringWithFormat:@"%@-%d.%@", [name stringByDeletingPathExtension], i, [name pathExtension]]]; } return NO; }
- (void)arrived:(NSString *)r count:(int)n of:(int)all { dispatch_async(dispatch_get_main_queue(), ^{ [self js:[C(NSString) stringWithFormat:@"window.app&&app.inbox('%@',%d)", r, n]]; if (n < all) [self js:[C(NSString) stringWithFormat:@"window.app&&app.say('%d of %d files could not be copied. Is the iPhone out of storage?')", all - n, all]]; [self busy:YES]; }); }
- (void)documentPicker:(id)p didPickDocumentsAtURLs:(NSArray *)l { NSString *r = roll; roll = nil; if (!r) return; [self busy:YES]; dispatch_async(dispatch_get_global_queue(0, 0), ^{ int n = 0; for (NSUInteger i = 0; i < [l count]; i++) { NSURL *u = [l objectAtIndex:i]; BOOL s = [u startAccessingSecurityScopedResource]; n += [self take:[u path] name:[u lastPathComponent] roll:r move:YES]; if (s) [u stopAccessingSecurityScopedResource]; } [self arrived:r count:n of:(int)[l count]]; }); }
- (void)documentPickerWasCancelled:(id)p { NSString *r = roll; roll = nil; if (r) [self js:[C(NSString) stringWithFormat:@"window.app&&app.inbox('%@',0)", r]]; }
- (void)picker:(UIViewController *)p didFinishPicking:(NSArray *)l { NSString *r = roll; roll = nil; [p dismissViewControllerAnimated:YES completion:nil]; if (!r) return; if (![l count]) { [self js:[C(NSString) stringWithFormat:@"window.app&&app.inbox('%@',0)", r]]; return; } [self busy:YES]; UTType *rawt = [C(UTType) typeWithIdentifier:@"public.camera-raw-image"]; dispatch_group_t g = dispatch_group_create(); __block int n = 0;
  for (NSUInteger i = 0; i < [l count]; i++) { NSItemProvider *v = [(PHPickerResult *)[l objectAtIndex:i] itemProvider]; NSArray *t = [v registeredTypeIdentifiers]; NSString *use = [t count] ? [t objectAtIndex:0] : nil; for (NSUInteger k = 0; k < [t count]; k++) if ([[C(UTType) typeWithIdentifier:[t objectAtIndex:k]] conformsToType:rawt]) use = [t objectAtIndex:k]; if (!use) continue;
    dispatch_group_enter(g); [v loadFileRepresentationForTypeIdentifier:use completionHandler:^(NSURL *u, NSError *e) { if (u) @synchronized(self) { n += [self take:[u path] name:[u lastPathComponent] roll:r move:NO]; } dispatch_group_leave(g); }]; }
  dispatch_group_notify(g, dispatch_get_main_queue(), ^{ [self arrived:r count:n of:(int)[l count]]; }); }
/* ---- finishing work while another app is in front ---- */
/** iOS stops apps that are not on screen unless they play sound. During work only, a silent sound is played; other music goes on. */
- (void)busy:(BOOL)on { ping = now(); if (on == busy) return; busy = on; [[C(UIApplication) sharedApplication] setIdleTimerDisabled:on || test]; AVAudioSession *s = [C(AVAudioSession) sharedInstance];
  if (on) { [s setCategory:@"AVAudioSessionCategoryPlayback" withOptions:1 error:0]; [s setActive:YES error:0]; if (!quiet) { enum { N = 16000 }; unsigned char *w = calloc(1, 44 + N); const unsigned h[] = {0x46464952, 36 + N, 0x45564157, 0x20746d66, 16, 0x00010001, 8000, 16000, 0x00100002, 0x61746164, N}; for (int i = 0; i < 44; i++) w[i] = h[i / 4] >> (i % 4 * 8); quiet = [[C(AVAudioPlayer) alloc] initWithData:[C(NSData) dataWithBytes:w length:44 + N] error:0]; free(w); [quiet setNumberOfLoops:-1]; } [quiet play];
    /* the sound keeps this app running, but the page is a process of its own: WebKit holds it awake for as long as a script call has not been answered, so one is left open until the work is done */
    [web callAsyncJavaScript:@"return new Promise(f=>{window.__rest?.();window.__rest=()=>f(1)})" arguments:nil inFrame:nil inContentWorld:[C(WKContentWorld) pageWorld] completionHandler:^(id r, NSError *e) {}]; }
  else { [self js:@"window.__rest?.()"]; [quiet pause]; [s setActive:NO error:0]; [self rest]; } }
- (void)interrupted:(NSNotification *)n { if (busy) { [[C(AVAudioSession) sharedInstance] setActive:YES error:0]; [quiet play]; } }
/** the page reports every few seconds while it works; if it went silent, stop holding iOS awake */
- (void)watch:(id)t { if (busy && now() - ping > 60) [self busy:NO]; }
- (void)rest { if (task) { NSUInteger t = task; task = 0; [[C(UIApplication) sharedApplication] endBackgroundTask:t]; } }
- (void)leaving:(id)n { [self rest]; task = [[C(UIApplication) sharedApplication] beginBackgroundTaskWithExpirationHandler:^{ [self rest]; }]; if (!busy) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5000000000LL), dispatch_get_main_queue(), ^{ if (!self->busy) [self rest]; }); }
- (void)awake:(id)n { [self rest]; core_check(); [self js:@"window.app&&app.inbox&&app.inbox()"]; }
/* ---- the page itself ---- */
- (void)webView:(id)w decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(NSInteger))f { f([[[[a request] URL] host] isEqualToString:@"127.0.0.1"] || [[[[a request] URL] scheme] isEqualToString:@"blob"]); }
- (void)again { core_check(); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500000000LL), dispatch_get_main_queue(), ^{ [self open]; }); }
- (void)webViewWebContentProcessDidTerminate:(id)w { if ([[C(UIApplication) sharedApplication] applicationState] == 0) low = !test; kills++; /* stopped while on screen: memory */ [self busy:NO]; [self again]; }   // rolls and edits are on disk and come back
- (void)webView:(id)w didFailProvisionalNavigation:(id)x withError:(NSError *)e { [self again]; }
@end
int main(int c, char **v) { @autoreleasepool { return UIApplicationMain(c, v, nil, @"NegApp"); } }
