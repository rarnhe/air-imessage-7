#include <notify.h>
#include "Manifest.h"

// SpringBoard handles normal taps. Other launch paths only signal the daemon.
int main(void) {
    return notify_post(APP_NOTIFY_PREFIX ".toggle") == NOTIFY_STATUS_OK ? 0 : 1;
}
