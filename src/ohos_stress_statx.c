// OpenHarmony compatibility shim for standalone wake_loop_stress executable.
#include <errno.h>
#include <stdint.h>

struct statx;
int statx(int dirfd, const char *path, int flags, unsigned int mask, struct statx *buf) {
    (void)dirfd; (void)path; (void)flags; (void)mask; (void)buf;
    errno = ENOSYS;
    return -1;
}
