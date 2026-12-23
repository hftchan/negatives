// The app's own small web server: the page, the photos on the phone, and a kept copy of what the mini PC provides.
int core_start(const char *pack, const char *data, const char *server, const char *token, int port); // returns the port, 0 on failure
void core_check(void);                     // after the app was asleep: reopen the door if iOS closed it
extern int core_local; // self-test: keep settings on the phone
const char *core_version(void);
