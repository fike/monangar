/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal static-pie musl dm-crypt ioctl helper for ibitus-cryptsetup (fike/ibitus-os#149). */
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

#define DM_IOCTL_TYPE 0xfd
#define DM_VERSION_MAJOR 4
#define DM_VERSION_MINOR 0
#define DM_VERSION_PATCHLEVEL 0
#define DM_MAX_TYPE_NAME 16
#define DM_NAME_LEN 128
#define DM_UUID_LEN 129
#define MAX_HEX_KEY_LEN 256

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
#define DM_TABLE_LOAD  _IOWR(DM_IOCTL_TYPE, 9, struct dm_ioctl_abi)

static void wipe_bytes(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    for (size_t i = 0; i < len; i++) {
        p[i] = 0;
    }
}

static unsigned int dm_major(uint64_t dev) {
    return (unsigned int)((dev >> 8) & 0xfffU);
}

static unsigned int dm_minor(uint64_t dev) {
    return (unsigned int)((dev & 0xffU) | ((dev >> 12) & 0xfff00U));
}

static bool is_valid_id(const char *s, size_t max_len) {
    if (s == NULL) {
        return false;
    }
    size_t len = strlen(s);
    if (len == 0 || len > max_len || strcmp(s, ".") == 0 || strcmp(s, "..") == 0) {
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

static void init_dm_hdr(struct dm_ioctl_abi *hdr, const char *name, const char *uuid) {
    memset(hdr, 0, sizeof(*hdr));
    hdr->version[0] = DM_VERSION_MAJOR;
    hdr->version[1] = DM_VERSION_MINOR;
    hdr->version[2] = DM_VERSION_PATCHLEVEL;
    hdr->data_size = sizeof(*hdr);
    hdr->data_start = sizeof(*hdr);
    snprintf(hdr->name, sizeof(hdr->name), "%s", name);
    if (uuid != NULL) {
        snprintf(hdr->uuid, sizeof(hdr->uuid), "%s", uuid);
    }
}

static int read_hex_key_stdin(char *out, size_t cap) {
    size_t used = 0;
    while (used < cap - 1) {
        ssize_t r = read(STDIN_FILENO, out + used, (cap - 1) - used);
        if (r < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (r == 0) {
            break;
        }
        used += (size_t)r;
    }
    while (used > 0 && (out[used - 1] == '\n' || out[used - 1] == '\r')) {
        used--;
    }
    out[used] = '\0';
    if (used == 0 || (used % 2) != 0 || used > MAX_HEX_KEY_LEN) {
        return -1;
    }
    for (size_t i = 0; i < used; i++) {
        unsigned char c = (unsigned char)out[i];
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok) {
            return -1;
        }
    }
    return 0;
}

static int cmd_remove(int argc, char **argv) {
    const char *name = NULL;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
            name = argv[++i];
        } else {
            fprintf(stderr, "ibitus-dm-crypt: unknown remove flag '%s'\n", argv[i]);
            return 2;
        }
    }
    if (name == NULL || !is_valid_id(name, 64)) {
        fprintf(stderr, "ibitus-dm-crypt: invalid or missing --name\n");
        return 2;
    }
    int ctrl_fd = open("/dev/mapper/control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        fprintf(stderr, "ibitus-dm-crypt: open /dev/mapper/control: %s\n", strerror(errno));
        return 1;
    }
    struct dm_ioctl_abi hdr;
    init_dm_hdr(&hdr, name, NULL);
    int rc = ioctl(ctrl_fd, DM_DEV_REMOVE, &hdr);
    int saved = errno;
    close(ctrl_fd);
    if (rc != 0) {
        fprintf(stderr, "ibitus-dm-crypt: DM_DEV_REMOVE '%s': %s\n", name, strerror(saved));
        return 1;
    }
    char node[256];
    snprintf(node, sizeof(node), "/dev/mapper/%s", name);
    (void)unlink(node);
    return 0;
}

static int cmd_create(int argc, char **argv) {
    const char *name = NULL;
    const char *uuid = NULL;
    const char *device = NULL;
    const char *cipher = NULL;
    uint64_t offset_sectors = 0;
    uint64_t length_sectors = 0;
    uint64_t sector_size = 512;
    uint64_t iv_offset = 0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
            name = argv[++i];
        } else if (strcmp(argv[i], "--uuid") == 0 && i + 1 < argc) {
            uuid = argv[++i];
        } else if (strcmp(argv[i], "--device") == 0 && i + 1 < argc) {
            device = argv[++i];
        } else if (strcmp(argv[i], "--cipher") == 0 && i + 1 < argc) {
            cipher = argv[++i];
        } else if (strcmp(argv[i], "--offset-sectors") == 0 && i + 1 < argc) {
            if (!parse_u64(argv[++i], &offset_sectors)) {
                fprintf(stderr, "ibitus-dm-crypt: invalid --offset-sectors\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--length-sectors") == 0 && i + 1 < argc) {
            if (!parse_u64(argv[++i], &length_sectors)) {
                fprintf(stderr, "ibitus-dm-crypt: invalid --length-sectors\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--sector-size") == 0 && i + 1 < argc) {
            if (!parse_u64(argv[++i], &sector_size)) {
                fprintf(stderr, "ibitus-dm-crypt: invalid --sector-size\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--iv-offset") == 0 && i + 1 < argc) {
            if (!parse_u64(argv[++i], &iv_offset)) {
                fprintf(stderr, "ibitus-dm-crypt: invalid --iv-offset\n");
                return 2;
            }
        } else {
            fprintf(stderr, "ibitus-dm-crypt: unknown create flag '%s'\n", argv[i]);
            return 2;
        }
    }

    if (name == NULL || !is_valid_id(name, 64) ||
        uuid == NULL || !is_valid_id(uuid, 120) ||
        !is_safe_dev_path(device) ||
        cipher == NULL || strcmp(cipher, "aes-xts-plain64") != 0 ||
        length_sectors == 0 ||
        sector_size < 512 || sector_size > 4096 || (sector_size & (sector_size - 1)) != 0) {
        fprintf(stderr, "ibitus-dm-crypt: invalid create parameters\n");
        return 2;
    }

    char hex_key[MAX_HEX_KEY_LEN + 4];
    memset(hex_key, 0, sizeof(hex_key));
    if (read_hex_key_stdin(hex_key, sizeof(hex_key)) != 0) {
        wipe_bytes(hex_key, sizeof(hex_key));
        fprintf(stderr, "ibitus-dm-crypt: invalid hex volume key on stdin\n");
        return 2;
    }

    int ctrl_fd = open("/dev/mapper/control", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (ctrl_fd < 0) {
        wipe_bytes(hex_key, sizeof(hex_key));
        fprintf(stderr, "ibitus-dm-crypt: open /dev/mapper/control: %s\n", strerror(errno));
        return 1;
    }

    _Alignas(struct dm_ioctl_abi) uint8_t buf[4096];
    struct dm_ioctl_abi *hdr = (struct dm_ioctl_abi *)buf;
    init_dm_hdr(hdr, name, uuid);
    if (ioctl(ctrl_fd, DM_DEV_CREATE, hdr) != 0) {
        fprintf(stderr, "ibitus-dm-crypt: DM_DEV_CREATE '%s': %s\n", name, strerror(errno));
        wipe_bytes(hex_key, sizeof(hex_key));
        close(ctrl_fd);
        return 1;
    }

    memset(buf, 0, sizeof(buf));
    init_dm_hdr(hdr, name, NULL);
    hdr->target_count = 1;
    struct dm_target_spec_abi spec;
    memset(&spec, 0, sizeof(spec));
    spec.sector_start = 0;
    spec.length = length_sectors;
    spec.next = 0;
    snprintf(spec.target_type, sizeof(spec.target_type), "crypt");
    memcpy(buf + sizeof(*hdr), &spec, sizeof(spec));

    char *params = (char *)(buf + sizeof(*hdr) + sizeof(spec));
    size_t max_params = sizeof(buf) - sizeof(*hdr) - sizeof(spec);
    int pn = 0;
    if (sector_size > 512) {
        pn = snprintf(
            params,
            max_params,
            "%s %s %llu %s %llu 1 sector_size:%llu",
            cipher,
            hex_key,
            (unsigned long long)iv_offset,
            device,
            (unsigned long long)offset_sectors,
            (unsigned long long)sector_size
        );
    } else {
        pn = snprintf(
            params,
            max_params,
            "%s %s %llu %s %llu",
            cipher,
            hex_key,
            (unsigned long long)iv_offset,
            device,
            (unsigned long long)offset_sectors
        );
    }
    wipe_bytes(hex_key, sizeof(hex_key));
    if (pn < 0 || (size_t)pn >= max_params) {
        wipe_bytes(buf, sizeof(buf));
        fprintf(stderr, "ibitus-dm-crypt: crypt table parameters overflow\n");
        init_dm_hdr(hdr, name, NULL);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        return 1;
    }
    hdr->data_size = (uint32_t)(sizeof(*hdr) + sizeof(spec) + (size_t)pn + 1);
    int load_rc = ioctl(ctrl_fd, DM_TABLE_LOAD, hdr);
    int load_err = errno;
    wipe_bytes(params, max_params);
    if (load_rc != 0) {
        fprintf(stderr, "ibitus-dm-crypt: DM_TABLE_LOAD '%s': %s\n", name, strerror(load_err));
        init_dm_hdr(hdr, name, NULL);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        return 1;
    }

    init_dm_hdr(hdr, name, NULL);
    if (ioctl(ctrl_fd, DM_DEV_SUSPEND, hdr) != 0) {
        fprintf(stderr, "ibitus-dm-crypt: DM_DEV_SUSPEND '%s': %s\n", name, strerror(errno));
        init_dm_hdr(hdr, name, NULL);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        return 1;
    }

    char node[256];
    snprintf(node, sizeof(node), "/dev/mapper/%s", name);
    (void)unlink(node);
    if (mknod(node, S_IFBLK | 0600, makedev(dm_major(hdr->dev), dm_minor(hdr->dev))) != 0) {
        fprintf(stderr, "ibitus-dm-crypt: mknod '%s': %s\n", node, strerror(errno));
        init_dm_hdr(hdr, name, NULL);
        (void)ioctl(ctrl_fd, DM_DEV_REMOVE, hdr);
        close(ctrl_fd);
        return 1;
    }
    close(ctrl_fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "ibitus-dm-crypt: expected 'create' or 'remove'\n");
        return 2;
    }
    if (strcmp(argv[1], "create") == 0) {
        return cmd_create(argc, argv);
    }
    if (strcmp(argv[1], "remove") == 0) {
        return cmd_remove(argc, argv);
    }
    fprintf(stderr, "ibitus-dm-crypt: unknown subcommand '%s'\n", argv[1]);
    return 2;
}
