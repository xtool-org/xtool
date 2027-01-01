#ifndef reflink_shim_h
#define reflink_shim_h

#ifdef __linux__
#include <linux/fs.h>
#include <sys/ioctl.h>

#ifndef FICLONE
#define FICLONE 0x40049409
#endif

static inline int xtl_reflink_fd(int dst_fd, int src_fd) {
    return ioctl(dst_fd, FICLONE, (long)src_fd);
}
#endif

#endif /* reflink_shim_h */
