// iOS has no system(); ImageMagick only uses it for helper programs, which this app never has.
static inline int nr_system(const char *c) { (void)c; return -1; }
