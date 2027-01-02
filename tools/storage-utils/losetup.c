/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal static-pie musl losetup for IbitusOS immutable rootfs (fike/ibitus-os#149). */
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
#include <sys/sysmacros.h>
#include <unistd.h>

#define LOOP_SET_FD       0x4C00
#define LOOP_CLR_FD       0x4C01
#define LOOP_SET_STATUS64 0x4C04
#define LOOP_CTL_GET_FREE 0x4C82
#define LO_NAME_SIZE      64
#define LO_KEY_SIZE       32
#define LO_FLAGS_READ_ONLY 1U

struct loop_info64_abi {
    uint64_t lo_device;
    uint64_t lo_inode;
    uint64_t lo_rdevice;
    uint64_t lo_offset;
    uint64_t lo_sizelimit;
    uint32_t lo_number;
    uint32_t lo_encrypt_type;
    uint32_t lo_encrypt_key_size;
    uint32_t lo_flags;
    uint8_t lo_file_name[LO_NAME_SIZE];
    uint8_t lo_crypt_name[LO_NAME_SIZE];
    uint8_t lo_encrypt_key[LO_KEY_SIZE];
    uint64_t lo_init[2];
};

static bool is_valid_loop_dev_path(const char *path) {
    const char *prefix = "/dev/loop";
    size_t plen = strlen(prefix);
    if (strncmp(path, prefix, plen) != 0) {
        return false;
    }
    const char *rest = path + plen;
    if (*rest == '\0') {
        return false;
    }
    for (const char *p = rest; *p != '\0'; p++) {
        if (*p < '0' || *p > '9') {
            return false;
        }
    }
    return true;
}

static int ensure_loop_node(int loop_num, char *out_path, size_t out_len) {
    int n = snprintf(out_path, out_len, "/dev/loop%d", loop_num);
    if (n < 0 || (size_t)n >= out_len) {
        errno = ENAMETOOLONG;
        return -1;
    }
    struct stat st;
    if (lstat(out_path, &st) == 0) {
        if (!S_ISBLK(st.st_mode)) {
            errno = ENOTBLK;
            return -1;
        }
        return 0;
    }
    if (errno != ENOENT) {
        return -1;
    }
    if (mknod(out_path, S_IFBLK | 0660, makedev(7, (unsigned int)loop_num)) != 0) {
        return -1;
    }
    return 0;
}

static int cmd_detach(const char *loop_path) {
    if (!is_valid_loop_dev_path(loop_path)) {
        fprintf(stderr, "losetup: invalid loop device path '%s'\n", loop_path);
        return 2;
    }
    int fd = open(loop_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "losetup: open '%s': %s\n", loop_path, strerror(errno));
        return 1;
    }
    int rc = ioctl(fd, LOOP_CLR_FD, 0);
    int saved = errno;
    close(fd);
    if (rc != 0) {
        fprintf(stderr, "losetup: LOOP_CLR_FD '%s': %s\n", loop_path, strerror(saved));
        return 1;
    }
    return 0;
}

static int cmd_attach(const char *file_path, bool read_only, bool show) {
    int img_flags = (read_only ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC;
    int img_fd = open(file_path, img_flags);
    if (img_fd < 0) {
        fprintf(stderr, "losetup: open '%s': %s\n", file_path, strerror(errno));
        return 1;
    }
    struct stat st;
    if (fstat(img_fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        fprintf(stderr, "losetup: target '%s' must be a regular non-symlink file\n", file_path);
        close(img_fd);
        return 1;
    }

    int ctrl_fd = open("/dev/loop-control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        fprintf(stderr, "losetup: open /dev/loop-control: %s\n", strerror(errno));
        close(img_fd);
        return 1;
    }
    int loop_num = ioctl(ctrl_fd, LOOP_CTL_GET_FREE);
    int saved = errno;
    close(ctrl_fd);
    if (loop_num < 0) {
        fprintf(stderr, "losetup: LOOP_CTL_GET_FREE: %s\n", strerror(saved));
        close(img_fd);
        return 1;
    }

    char loop_path[64];
    if (ensure_loop_node(loop_num, loop_path, sizeof(loop_path)) != 0) {
        fprintf(stderr, "losetup: prepare %s: %s\n", loop_path, strerror(errno));
        close(img_fd);
        return 1;
    }

    int loop_fd = open(loop_path, img_flags);
    if (loop_fd < 0) {
        fprintf(stderr, "losetup: open %s: %s\n", loop_path, strerror(errno));
        close(img_fd);
        return 1;
    }
    if (ioctl(loop_fd, LOOP_SET_FD, img_fd) != 0) {
        fprintf(stderr, "losetup: LOOP_SET_FD %s: %s\n", loop_path, strerror(errno));
        close(loop_fd);
        close(img_fd);
        return 1;
    }

    struct loop_info64_abi info;
    memset(&info, 0, sizeof(info));
    /* Never set LO_FLAGS_AUTOCLEAR: process exit must keep the loop backing active. */
    if (read_only) {
        info.lo_flags = LO_FLAGS_READ_ONLY;
    }
    size_t copy_len = strnlen(file_path, LO_NAME_SIZE - 1);
    memcpy(info.lo_file_name, file_path, copy_len);
    if (ioctl(loop_fd, LOOP_SET_STATUS64, &info) != 0) {
        fprintf(stderr, "losetup: LOOP_SET_STATUS64 %s: %s\n", loop_path, strerror(errno));
        (void)ioctl(loop_fd, LOOP_CLR_FD, 0);
        close(loop_fd);
        close(img_fd);
        return 1;
    }

    close(loop_fd);
    close(img_fd);
    if (show) {
        printf("%s\n", loop_path);
    }
    return 0;
}

int main(int argc, char **argv) {
    bool opt_find = false;
    bool opt_show = false;
    bool opt_ro = false;
    bool opt_detach = false;
    bool after_sep = false;
    const char *target = NULL;

    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (!after_sep && strcmp(arg, "--") == 0) {
            after_sep = true;
            continue;
        }
        if (!after_sep && arg[0] == '-') {
            if (strcmp(arg, "--find") == 0 || strcmp(arg, "-f") == 0) {
                opt_find = true;
            } else if (strcmp(arg, "--show") == 0) {
                opt_show = true;
            } else if (strcmp(arg, "--read-only") == 0 || strcmp(arg, "-r") == 0) {
                opt_ro = true;
            } else if (strcmp(arg, "-d") == 0 || strcmp(arg, "--detach") == 0) {
                opt_detach = true;
            } else {
                fprintf(stderr, "losetup: unsupported flag '%s'\n", arg);
                return 2;
            }
            continue;
        }
        if (target != NULL) {
            fprintf(stderr, "losetup: unexpected extra argument '%s'\n", arg);
            return 2;
        }
        target = arg;
    }

    if (target == NULL) {
        fprintf(stderr, "losetup: missing target argument\n");
        return 2;
    }
    if (opt_detach) {
        if (opt_find || opt_show || opt_ro) {
            fprintf(stderr, "losetup: -d cannot be combined with attach flags\n");
            return 2;
        }
        return cmd_detach(target);
    }
    if (!opt_find) {
        fprintf(stderr, "losetup: expected --find or -d\n");
        return 2;
    }
    return cmd_attach(target, opt_ro, opt_show);
}
