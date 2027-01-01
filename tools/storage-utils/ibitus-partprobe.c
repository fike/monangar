// SPDX-License-Identifier: Apache-2.0
/* Minimal static-pie musl helper invoking ioctl(BLKRRPART) on a validated /dev/ block device. */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BLKRRPART _IO(0x12, 95)

static int has_parent_traversal(const char *path) {
    const char *p = path;
    while (*p != '\0') {
        if (p[0] == '.' && p[1] == '.' && (p[2] == '/' || p[2] == '\0')) {
            return 1;
        }
        while (*p != '\0' && *p != '/') {
            p++;
        }
        while (*p == '/') {
            p++;
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2 || argv[1] == NULL || argv[1][0] == '\0') {
        fprintf(stderr, "usage: ibitus-partprobe /dev/<block-device>\n");
        return 2;
    }
    const char *dev = argv[1];
    if (strncmp(dev, "/dev/", 5) != 0 || dev[5] == '\0' || has_parent_traversal(dev)) {
        fprintf(stderr, "ibitus-partprobe error: invalid block device path '%s'\n", dev);
        return 2;
    }

    int fd = open(dev, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "ibitus-partprobe error: open '%s': %s\n", dev, strerror(errno));
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "ibitus-partprobe error: fstat '%s': %s\n", dev, strerror(errno));
        close(fd);
        return 1;
    }
    if (!S_ISBLK(st.st_mode)) {
        fprintf(stderr, "ibitus-partprobe error: '%s' is not a block device\n", dev);
        close(fd);
        return 1;
    }

    struct timespec delay = { .tv_sec = 0, .tv_nsec = 100000000L };
    int rc = -1;
    int last_err = 0;
    for (int attempt = 0; attempt < 10; attempt++) {
        rc = ioctl(fd, BLKRRPART, 0);
        if (rc == 0) {
            break;
        }
        last_err = errno;
        if (last_err != EBUSY) {
            break;
        }
        nanosleep(&delay, NULL);
    }
    close(fd);
    if (rc != 0) {
        fprintf(stderr, "ibitus-partprobe error: BLKRRPART '%s': %s\n", dev, strerror(last_err));
        return 1;
    }
    return 0;
}
