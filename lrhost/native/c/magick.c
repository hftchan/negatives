// ImageMagick's command line, called as a function. Several commands may run at once on different threads.
#include "native.h"
#include "MagickWand/MagickWand.h"
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
void nr_magick_start(void) { MagickCoreGenesis("magick", MagickFalse); SetMagickResourceLimit(ThreadResource, 1); }
static void text(ExceptionInfo *e, char **o) { char b[4096]; size_t n = 0; b[0] = 0; LockSemaphoreInfo(e->semaphore); ResetLinkedListIterator((LinkedListInfo *)e->exceptions); const ExceptionInfo *p; while ((p = (const ExceptionInfo *)GetNextValueInLinkedList((LinkedListInfo *)e->exceptions)) && n < sizeof b - 300) n += snprintf(b + n, 300, "%s%.140s (%.140s)", n ? "\n" : "", p->reason ? p->reason : "", p->description ? p->description : ""); UnlockSemaphoreInfo(e->semaphore); *o = n ? strdup(b) : 0; }
int nr_magick(int argc, char **argv, char **error) { ExceptionInfo *e = AcquireExceptionInfo(); ImageInfo *i = AcquireImageInfo(); /* the parser may change the words it is given */ char **a = malloc(sizeof *a * (argc + 1)), **k = malloc(sizeof *k * argc); for (int n = 0; n < argc; n++) a[n] = k[n] = strdup(argv[n]); a[argc] = 0;
  MagickBooleanType ok = MagickImageCommand(i, argc, a, 0, e); if (error) text(e, error); int bad = !ok || e->severity >= ErrorException; for (int n = 0; n < argc; n++) free(k[n]); free(a); free(k); DestroyImageInfo(i); DestroyExceptionInfo(e); return bad; }
void nr_magick_forget(const char *key) { DeleteImageRegistry(key); }
