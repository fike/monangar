/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal static-pie musl veritysetup for IbitusOS immutable rootfs (fike/ibitus-os#149). */
#define _GNU_SOURCE
#include <dirent.h>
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

#define LOOP_SET_FD        0x4C00
#define LOOP_CLR_FD        0x4C01
#define LOOP_SET_STATUS64  0x4C04
#define LOOP_CTL_GET_FREE  0x4C82
#define LO_NAME_SIZE       64
#define LO_KEY_SIZE        32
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

#define DM_IOCTL_TYPE 0xfd
#define DM_VERSION_MAJOR 4
#define DM_VERSION_MINOR 0
#define DM_VERSION_PATCHLEVEL 0
#define DM_MAX_TYPE_NAME 16
#define DM_NAME_LEN 128
#define DM_UUID_LEN 129
#define DM_READONLY_FLAG (1U << 0)

struct dm_ioctl_abi {
    uint32_t version[3];
    uint32_t data_size;
    uint32_t data_start;
    uint32_t target_count;
    int32_t open_count;
    uint32_t flags;
    uint32_t event_nr;
    uint32_t padding;
    uint64_t dev;
    char name[DM_NAME_LEN];
    char uuid[DM_UUID_LEN];
    char data[7];
};

struct dm_target_spec_abi {
    uint64_t sector_start;
    uint64_t length;
    int32_t status;
    uint32_t next;
    char target_type[DM_MAX_TYPE_NAME];
};

#define DM_DEV_CREATE  _IOWR(DM_IOCTL_TYPE, 3, struct dm_ioctl_abi)
#define DM_DEV_REMOVE  _IOWR(DM_IOCTL_TYPE, 4, struct dm_ioctl_abi)
#define DM_DEV_SUSPEND _IOWR(DM_IOCTL_TYPE, 6, struct dm_ioctl_abi)
#define DM_DEV_STATUS  _IOWR(DM_IOCTL_TYPE, 7, struct dm_ioctl_abi)
#define DM_TABLE_LOAD  _IOWR(DM_IOCTL_TYPE, 9, struct dm_ioctl_abi)

static unsigned int dm_major(uint64_t dev) {
    return (unsigned int)((dev >> 8) & 0xfffU);
}

static unsigned int dm_minor(uint64_t dev) {
    return (unsigned int)((dev & 0xffU) | ((dev >> 12) & 0xfff00U));
}

static bool is_valid_dm_name(const char *s) {
    if (s == NULL) {
        return false;
    }
    size_t len = strlen(s);
    if (len == 0 || len > 120 || strcmp(s, ".") == 0 || strcmp(s, "..") == 0) {
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.';
        if (!ok) {
            return false;
        }
    }
    return true;
}

static bool is_safe_dev_path(const char *s) {
    if (s == NULL || s[0] != '/') {
        return false;
    }
    size_t len = strlen(s);
    if (len < 2 || len > 256 || s[len - 1] == '/' || strstr(s, "..") != NULL) {
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c <= ' ' || c >= 0x7f) {
            return false;
        }
    }
    return true;
}

static bool is_hex64(const char *s) {
    if (strlen(s) != 64) {
        return false;
    }
    for (size_t i = 0; i < 64; i++) {
        unsigned char c = (unsigned char)s[i];
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!ok) {
            return false;
        }
    }
    return true;
}

static uint32_t read_le32(const uint8_t *p) {
    return ((uint32_t)p[0]) | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t read_le16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0]) | ((uint16_t)p[1] << 8));
}

static uint64_t read_le64(const uint8_t *p) {
    return ((uint64_t)read_le32(p)) | ((uint64_t)read_le32(p + 4) << 32);
}

static bool is_valid_verity_blk_size(uint32_t sz) {
    return sz >= 512 && sz <= 65536 && (sz & (sz - 1)) == 0;
}

static void init_dm_hdr(struct dm_ioctl_abi *hdr, const char *name, uint32_t flags) {
    memset(hdr, 0, sizeof(*hdr));
    hdr->version[0] = DM_VERSION_MAJOR;
    hdr->version[1] = DM_VERSION_MINOR;
    hdr->version[2] = DM_VERSION_PATCHLEVEL;
    hdr->data_size = sizeof(*hdr);
    hdr->data_start = sizeof(*hdr);
    hdr->flags = flags;
    snprintf(hdr->name, sizeof(hdr->name), "%s", name);
}

static int attach_ro_loop(const char *file_path, char *out_path, size_t out_len) {
    int img_fd = open(file_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (img_fd < 0) {
        return -1;
    }
    int ctrl_fd = open("/dev/loop-control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        close(img_fd);
        return -1;
    }
    int loop_num = ioctl(ctrl_fd, LOOP_CTL_GET_FREE);
    close(ctrl_fd);
    if (loop_num < 0) {
        close(img_fd);
        return -1;
    }
    int n = snprintf(out_path, out_len, "/dev/loop%d", loop_num);
    if (n < 0 || (size_t)n >= out_len) {
        close(img_fd);
        errno = ENAMETOOLONG;
        return -1;
    }
    struct stat st;
    if (lstat(out_path, &st) != 0) {
        if (errno != ENOENT || mknod(out_path, S_IFBLK | 0660, makedev(7, (unsigned int)loop_num)) != 0) {
            close(img_fd);
            return -1;
        }
    } else if (!S_ISBLK(st.st_mode)) {
        close(img_fd);
        errno = ENOTBLK;
        return -1;
    }
    int loop_fd = open(out_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (loop_fd < 0) {
        close(img_fd);
        return -1;
    }
    if (ioctl(loop_fd, LOOP_SET_FD, img_fd) != 0) {
        close(loop_fd);
        close(img_fd);
        return -1;
    }
    struct loop_info64_abi info;
    memset(&info, 0, sizeof(info));
    /* Never set LO_FLAGS_AUTOCLEAR so the hash tree stays bound after exit. */
    info.lo_flags = LO_FLAGS_READ_ONLY;
    size_t copy_len = strnlen(file_path, LO_NAME_SIZE - 1);
    memcpy(info.lo_file_name, file_path, copy_len);
    if (ioctl(loop_fd, LOOP_SET_STATUS64, &info) != 0) {
        (void)ioctl(loop_fd, LOOP_CLR_FD, 0);
        close(loop_fd);
        close(img_fd);
        return -1;
    }
    close(loop_fd);
    close(img_fd);
    return 0;
}

static void detach_loop_quiet(const char *loop_path) {
    int fd = open(loop_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0) {
        (void)ioctl(fd, LOOP_CLR_FD, 0);
        close(fd);
    }
}

static bool loop_backing_is_verity(const char *loop_name) {
    char backing_sys[256];
    int n = snprintf(backing_sys, sizeof(backing_sys), "/sys/block/%s/loop/backing_file", loop_name);
    if (n < 0 || (size_t)n >= sizeof(backing_sys)) {
        return false;
    }
    int fd = open(backing_sys, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    char path[512];
    ssize_t r = read(fd, path, sizeof(path) - 1);
    close(fd);
    if (r <= 0) {
        return false;
    }
    path[r] = '\0';
    while (r > 0 && (path[r - 1] == '\n' || path[r - 1] == '\r')) {
        path[--r] = '\0';
    }
    const char *suffix = ".verity";
    size_t slen = strlen(suffix);
    return (size_t)r >= slen && strcmp(path + (size_t)r - slen, suffix) == 0;
}

static size_t collect_verity_slave_loops(uint64_t dev, char out_loops[4][64]) {
    char slaves_dir[128];
    int n = snprintf(
        slaves_dir,
        sizeof(slaves_dir),
        "/sys/dev/block/%u:%u/slaves",
        dm_major(dev),
        dm_minor(dev)
    );
    if (n < 0 || (size_t)n >= sizeof(slaves_dir)) {
        return 0;
    }
    DIR *dp = opendir(slaves_dir);
    if (dp == NULL) {
        return 0;
    }
    size_t count = 0;
    struct dirent *ent;
    while (count < 4 && (ent = readdir(dp)) != NULL) {
        if (strncmp(ent->d_name, "loop", 4) != 0) {
            continue;
        }
        if (ent->d_name[4] < '0' || ent->d_name[4] > '9') {
            continue;
        }
        if (!loop_backing_is_verity(ent->d_name)) {
            continue;
        }
        int ln = snprintf(out_loops[count], sizeof(out_loops[count]), "/dev/%s", ent->d_name);
        if (ln > 0 && (size_t)ln < sizeof(out_loops[count])) {
            count++;
        }
    }
    closedir(dp);
    return count;
}

static int cmd_close(const char *dm_name) {
    if (!is_valid_dm_name(dm_name)) {
        fprintf(stderr, "veritysetup: invalid mapper name '%s'\n", dm_name);
        return 2;
    }
    int ctrl_fd = open("/dev/mapper/control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        fprintf(stderr, "veritysetup: open /dev/mapper/control: %s\n", strerror(errno));
        return 1;
    }
    struct dm_ioctl_abi hdr;
    char slave_loops[4][64];
    size_t slave_count = 0;
    init_dm_hdr(&hdr, dm_name, 0);
    if (ioctl(ctrl_fd, DM_DEV_STATUS, &hdr) == 0 && hdr.dev != 0) {
        slave_count = collect_verity_slave_loops(hdr.dev, slave_loops);
    }
    init_dm_hdr(&hdr, dm_name, 0);
    int rc = ioctl(ctrl_fd, DM_DEV_REMOVE, &hdr);
    int saved = errno;
    close(ctrl_fd);
    if (rc != 0) {
        fprintf(stderr, "veritysetup: DM_DEV_REMOVE '%s': %s\n", dm_name, strerror(saved));
        return 1;
    }
    for (size_t i = 0; i < slave_count; i++) {
        detach_loop_quiet(slave_loops[i]);
    }
    char node[256];
    snprintf(node, sizeof(node), "/dev/mapper/%s", dm_name);
    (void)unlink(node);
    return 0;
}

static int cmd_open(const char *data_dev, const char *dm_name, const char *hash_arg, const char *root_hash) {
    if (!is_safe_dev_path(data_dev)) {
        fprintf(stderr, "veritysetup: invalid data device path '%s'\n", data_dev);
        return 2;
    }
    if (!is_valid_dm_name(dm_name)) {
        fprintf(stderr, "veritysetup: invalid mapper name '%s'\n", dm_name);
        return 2;
    }
    if (!is_hex64(root_hash)) {
        fprintf(stderr, "veritysetup: root hash must be 64 hex characters\n");
        return 2;
    }

    int hfd = open(hash_arg, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (hfd < 0) {
        fprintf(stderr, "veritysetup: open hash device '%s': %s\n", hash_arg, strerror(errno));
        return 1;
    }
    struct stat hst;
    if (fstat(hfd, &hst) != 0) {
        close(hfd);
        fprintf(stderr, "veritysetup: fstat hash device '%s': %s\n", hash_arg, strerror(errno));
        return 1;
    }
    uint8_t sb[512];
    size_t got = 0;
    while (got < sizeof(sb)) {
        ssize_t r = read(hfd, sb + got, sizeof(sb) - got);
        if (r < 0 && errno == EINTR) {
            continue;
        }
        if (r <= 0) {
            close(hfd);
            fprintf(stderr, "veritysetup: short dm-verity superblock read\n");
            return 1;
        }
        got += (size_t)r;
    }
    close(hfd);

    if (memcmp(sb, "verity\0\0", 8) != 0) {
        fprintf(stderr, "veritysetup: invalid dm-verity superblock magic\n");
        return 1;
    }
    uint32_t version = read_le32(sb + 8);
    uint32_t hash_type = read_le32(sb + 12);
    char alg[33];
    memcpy(alg, sb + 32, 32);
    alg[32] = '\0';
    uint32_t data_blk_sz = read_le32(sb + 64);
    uint32_t hash_blk_sz = read_le32(sb + 68);
    uint64_t data_blocks = read_le64(sb + 72);
    uint16_t salt_size = read_le16(sb + 80);

    if (version != 1 || hash_type != 1 || strcmp(alg, "sha256") != 0 ||
        !is_valid_verity_blk_size(data_blk_sz) || !is_valid_verity_blk_size(hash_blk_sz) ||
        data_blocks == 0 || salt_size > 256) {
        fprintf(stderr, "veritysetup: unsupported dm-verity superblock parameters\n");
        return 1;
    }

    char salt_hex[513];
    if (salt_size == 0) {
        salt_hex[0] = '-';
        salt_hex[1] = '\0';
    } else {
        static const char hex[] = "0123456789abcdef";
        for (uint16_t i = 0; i < salt_size; i++) {
            uint8_t b = sb[88 + i];
            salt_hex[i * 2] = hex[b >> 4];
            salt_hex[i * 2 + 1] = hex[b & 0x0f];
        }
        salt_hex[salt_size * 2] = '\0';
    }

    char hash_loop[64];
    const char *hash_dev_path = hash_arg;
    bool attached_hash_loop = false;
    if (S_ISREG(hst.st_mode)) {
        if (attach_ro_loop(hash_arg, hash_loop, sizeof(hash_loop)) != 0) {
            fprintf(stderr, "veritysetup: attach loop for hash '%s': %s\n", hash_arg, strerror(errno));
            return 1;
        }
        hash_dev_path = hash_loop;
        attached_hash_loop = true;
    } else if (!S_ISBLK(hst.st_mode)) {
        fprintf(stderr, "veritysetup: hash target '%s' is neither regular file nor block device\n", hash_arg);
        return 1;
    }

    int ctrl_fd = open("/dev/mapper/control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        fprintf(stderr, "veritysetup: open /dev/mapper/control: %s\n", strerror(errno));
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }

    _Alignas(struct dm_ioctl_abi) uint8_t buf[4096];
    struct dm_ioctl_abi *hdr = (struct dm_ioctl_abi *)buf;
    init_dm_hdr(hdr, dm_name, DM_READONLY_FLAG);
    snprintf(hdr->uuid, sizeof(hdr->uuid), "CRYPT-VERITY-%s", dm_name);
    if (ioctl(ctrl_fd, DM_DEV_CREATE, hdr) != 0) {
        fprintf(stderr, "veritysetup: DM_DEV_CREATE '%s': %s\n", dm_name, strerror(errno));
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }

    memset(buf, 0, sizeof(buf));
    init_dm_hdr(hdr, dm_name, DM_READONLY_FLAG);
    hdr->target_count = 1;
    uint64_t sectors_per_blk = (uint64_t)(data_blk_sz / 512);
    if (data_blocks > UINT64_MAX / sectors_per_blk) {
        fprintf(stderr, "veritysetup: data_blocks * sectors_per_blk overflow\n");
        init_dm_hdr(hdr, dm_name, 0);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }
    struct dm_target_spec_abi spec;
    memset(&spec, 0, sizeof(spec));
    spec.sector_start = 0;
    spec.length = data_blocks * sectors_per_blk;
    spec.next = 0;
    snprintf(spec.target_type, sizeof(spec.target_type), "verity");
    memcpy(buf + sizeof(*hdr), &spec, sizeof(spec));

    char *params = (char *)(buf + sizeof(*hdr) + sizeof(spec));
    size_t max_params = sizeof(buf) - sizeof(*hdr) - sizeof(spec);
    int pn = snprintf(
        params,
        max_params,
        "1 %s %s %u %u %llu 1 sha256 %s %s",
        data_dev,
        hash_dev_path,
        data_blk_sz,
        hash_blk_sz,
        (unsigned long long)data_blocks,
        root_hash,
        salt_hex
    );
    if (pn < 0 || (size_t)pn >= max_params) {
        fprintf(stderr, "veritysetup: dm-verity table parameters too long\n");
        init_dm_hdr(hdr, dm_name, 0);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }
    hdr->data_size = (uint32_t)(sizeof(*hdr) + sizeof(spec) + (size_t)pn + 1);
    if (ioctl(ctrl_fd, DM_TABLE_LOAD, hdr) != 0) {
        fprintf(stderr, "veritysetup: DM_TABLE_LOAD '%s': %s\n", dm_name, strerror(errno));
        init_dm_hdr(hdr, dm_name, 0);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }

    init_dm_hdr(hdr, dm_name, DM_READONLY_FLAG);
    if (ioctl(ctrl_fd, DM_DEV_SUSPEND, hdr) != 0) {
        fprintf(stderr, "veritysetup: DM_DEV_SUSPEND '%s': %s\n", dm_name, strerror(errno));
        init_dm_hdr(hdr, dm_name, 0);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }

    char node[256];
    snprintf(node, sizeof(node), "/dev/mapper/%s", dm_name);
    (void)unlink(node);
    if (mknod(node, S_IFBLK | 0600, makedev(dm_major(hdr->dev), dm_minor(hdr->dev))) != 0) {
        fprintf(stderr, "veritysetup: mknod '%s': %s\n", node, strerror(errno));
        init_dm_hdr(hdr, dm_name, 0);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        if (attached_hash_loop) {
            detach_loop_quiet(hash_loop);
        }
        return 1;
    }
    close(ctrl_fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "veritysetup: expected subcommand 'open' or 'close'\n");
        return 2;
    }
    const char *sub = argv[1];
    const char *pos[4] = {NULL, NULL, NULL, NULL};
    int npos = 0;
    bool after_sep = false;

    for (int i = 2; i < argc; i++) {
        const char *arg = argv[i];
        if (!after_sep && strcmp(arg, "--") == 0) {
            after_sep = true;
            continue;
        }
        if (!after_sep && arg[0] == '-') {
            if (strcmp(arg, "--readonly") == 0 || strcmp(arg, "-r") == 0) {
                continue;
            }
            fprintf(stderr, "veritysetup: unsupported flag '%s'\n", arg);
            return 2;
        }
        if (npos >= 4) {
            fprintf(stderr, "veritysetup: too many arguments\n");
            return 2;
        }
        pos[npos++] = arg;
    }

    if (strcmp(sub, "close") == 0) {
        if (npos != 1) {
            fprintf(stderr, "veritysetup: close expects <dm_name>\n");
            return 2;
        }
        return cmd_close(pos[0]);
    }
    if (strcmp(sub, "open") == 0) {
        if (npos != 4) {
            fprintf(stderr, "veritysetup: open expects <data_dev> <dm_name> <hash_dev> <root_hash>\n");
            return 2;
        }
        return cmd_open(pos[0], pos[1], pos[2], pos[3]);
    }
    fprintf(stderr, "veritysetup: unknown subcommand '%s'\n", sub);
    return 2;
}
