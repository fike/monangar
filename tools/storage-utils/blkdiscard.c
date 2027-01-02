/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal static-pie musl blkdiscard for IbitusOS immutable rootfs (fike/ibitus-os#149). */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#define BLKGETSIZE64  _IOR(0x12, 114, size_t)
#define BLKDISCARD    _IO(0x12, 119)
#define BLKSECDISCARD _IO(0x12, 125)

static bool parse_u64(const char *raw, uint64_t *out) {
    if (raw == NULL || raw[0] < '0' || raw[0] > '9') {
        return false;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long val = strtoull(raw, &end, 10);
    if (errno != 0 || end == raw || *end != '\0') {
        return false;
    }
    *out = (uint64_t)val;
    return true;
}

int main(int argc, char **argv) {
    bool secure = false;
    bool has_length = false;
    uint64_t offset = 0;
    uint64_t length = 0;
    bool after_sep = false;
    const char *dev_path = NULL;

    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (!after_sep && strcmp(arg, "--") == 0) {
            after_sep = true;
            continue;
        }
        if (!after_sep && arg[0] == '-') {
            if (strcmp(arg, "--secure") == 0 || strcmp(arg, "-s") == 0) {
                secure = true;
            } else if (strcmp(arg, "--offset") == 0 || strcmp(arg, "-o") == 0) {
                if (++i >= argc || !parse_u64(argv[i], &offset)) {
                    fprintf(stderr, "blkdiscard: invalid --offset\n");
                    return 2;
                }
            } else if (strcmp(arg, "--length") == 0 || strcmp(arg, "-l") == 0) {
                if (++i >= argc || !parse_u64(argv[i], &length)) {
                    fprintf(stderr, "blkdiscard: invalid --length\n");
                    return 2;
                }
                has_length = true;
            } else {
                fprintf(stderr, "blkdiscard: unsupported flag '%s'\n", arg);
                return 2;
            }
            continue;
        }
        if (dev_path != NULL) {
            fprintf(stderr, "blkdiscard: unexpected extra argument '%s'\n", arg);
            return 2;
        }
        dev_path = arg;
    }

    if (dev_path == NULL) {
        fprintf(stderr, "blkdiscard: missing block device argument\n");
        return 2;
    }

    int fd = open(dev_path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "blkdiscard: open '%s': %s\n", dev_path, strerror(errno));
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISBLK(st.st_mode)) {
        fprintf(stderr, "blkdiscard: target '%s' is not a block device\n", dev_path);
        close(fd);
        return 1;
    }

    uint64_t dev_size = 0;
    if (ioctl(fd, BLKGETSIZE64, &dev_size) != 0) {
        fprintf(stderr, "blkdiscard: BLKGETSIZE64 '%s': %s\n", dev_path, strerror(errno));
        close(fd);
        return 1;
    }
    if (offset >= dev_size || (offset % 512) != 0) {
        fprintf(stderr, "blkdiscard: invalid offset %llu for device size %llu\n",
                (unsigned long long)offset, (unsigned long long)dev_size);
        close(fd);
        return 2;
    }
    uint64_t avail = dev_size - offset;
    uint64_t discard_len = has_length ? (length < avail ? length : avail) : avail;
    discard_len -= (discard_len % 512);
    if (discard_len == 0) {
        close(fd);
        return 0;
    }

    uint64_t range[2] = {offset, discard_len};
    unsigned long req = secure ? BLKSECDISCARD : BLKDISCARD;
    if (ioctl(fd, req, range) != 0) {
        int saved = errno;
        close(fd);
        fprintf(stderr, "blkdiscard: %s failed: %s\n",
                secure ? "BLKSECDISCARD" : "BLKDISCARD", strerror(saved));
        return 1;
    }
    close(fd);
    return 0;
}
