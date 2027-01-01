#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Live QEMU/KVM + OVMF Secure Boot + swtpm verification for the v0.3.0 Kubernetes,
# Cilium eBPF (BTF/bpffs), overlayfs, datacenter networking (veth/bond/VLAN/bridge/VRF),
# NVMe, VirtIO-SCSI, XFS, PSI, and KSPP kernel profile (fike/monangar#8, fike/ibitus-os#31).
set -euo pipefail
umask 0022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=0
BOOT_TIMEOUT_SECS="${IBITUS_KERNEL_CAPS_TIMEOUT:-30}"
KERNEL_VERSION="${IBITUS_KERNEL_VERSION:-6.12.121}"
KERNEL_IMG="${IBITUS_KERNEL_IMG:-${REPO_ROOT}/cache/vmlinuz-${KERNEL_VERSION}-ibitus}"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
OVMF_VARS_TEMPLATE="${OVMF_VARS_TEMPLATE:-/usr/share/OVMF/OVMF_VARS_4M.snakeoil.fd}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--timeout SECS] [--kernel PATH]

Boots the hardened Linux ${KERNEL_VERSION} kernel in QEMU/KVM + OVMF Secure Boot + swtpm
with virtual NVMe and VirtIO-SCSI disks and runs a static-pie musl probe verifying:
  - /sys/kernel/btf/vmlinux (BTF CO-RE) and /sys/fs/bpf (bpffs)
  - overlayfs mount over tmpfs (lower/upper/work -> merged)
  - NETLINK_ROUTE creation of veth0/veth1, bond0 (802.3ad), bond0.100 (VLAN), br0, vrf0
  - /dev/nvme0n1, /dev/sda (VirtIO-SCSI), XFS/ext4/erofs/fuse, PSI, cgroup v2
  - lockdown=[integrity], cgroup_no_v1=all, io_uring_disabled=2, zero /bin/sh, Landlock ABI
EOF
}

require_arg() {
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: $1 requires a non-empty argument" >&2
        usage >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --timeout)
            require_arg "$@"
            BOOT_TIMEOUT_SECS="$2"
            shift 2
            ;;
        --kernel)
            require_arg "$@"
            KERNEL_IMG="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if ! [[ "${BOOT_TIMEOUT_SECS}" =~ ^[0-9]+$ ]] || [ "${BOOT_TIMEOUT_SECS}" -lt 1 ]; then
    echo "ERROR: --timeout must be >= 1 integer seconds, got '${BOOT_TIMEOUT_SECS}'" >&2
    exit 2
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] Would compile static-pie musl kernel-caps probe and pack minimal EROFS+dm-verity+UKI GPT disk using ${KERNEL_IMG}"
    echo "[dry-run] Would boot QEMU/KVM + OVMF Secure Boot + swtpm with virtual NVMe + VirtIO-SCSI disks (timeout=${BOOT_TIMEOUT_SECS}s)"
    echo "[dry-run] Would assert BTF, bpffs, overlayfs, NETLINK_ROUTE (veth/bond/vlan/bridge/vrf), NVMe/SCSI/XFS, PSI, cgroup v2, lockdown=[integrity], io_uring_disabled=2, no /bin/sh, and Landlock ABI >= 1"
    exit 0
fi

for bin_req in qemu-system-x86_64 swtpm musl-gcc mkfs.erofs veritysetup openssl sbsign sbattach sbverify sfdisk mkfs.vfat mmd mcopy python3 truncate; do
    if ! command -v "${bin_req}" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '${bin_req}'" >&2
        exit 1
    fi
done
if [ ! -x /usr/bin/ukify ]; then
    echo "ERROR: missing /usr/bin/ukify" >&2
    exit 1
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    echo "ERROR: /dev/kvm unavailable" >&2
    exit 1
fi
if [ ! -f "${KERNEL_IMG}" ]; then
    echo "ERROR: kernel image not found at '${KERNEL_IMG}'" >&2
    exit 1
fi
if [ ! -f "${OVMF_CODE}" ] || [ ! -f "${OVMF_VARS_TEMPLATE}" ]; then
    echo "ERROR: OVMF Secure Boot firmware missing (${OVMF_CODE}, ${OVMF_VARS_TEMPLATE})" >&2
    exit 1
fi

WORK_DIR="$(mktemp -d)"
QEMU_PID=""
TPM_STATE="${WORK_DIR}/swtpm"
SERIAL_LOG="${WORK_DIR}/serial.log"
SNAKEOIL_TMP_KEY=""

stop_pid_file() {
    local pid_file="$1"
    if [ -f "${pid_file}" ]; then
        local pid
        pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
        fi
    fi
}

cleanup() {
    set +e
    if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null || true
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    stop_pid_file "${TPM_STATE}/swtpm.pid"
    if [ -n "${SNAKEOIL_TMP_KEY}" ]; then
        rm -f "${SNAKEOIL_TMP_KEY}"
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

if [ -n "${IBITUS_UEFI_KEY:-}" ] && [ -n "${IBITUS_UEFI_CERT:-}" ]; then
    UEFI_SB_KEY="${IBITUS_UEFI_KEY}"
    UEFI_SB_CERT="${IBITUS_UEFI_CERT}"
else
    SNAKEOIL_KEY="/usr/share/ovmf/PkKek-1-snakeoil.key"
    SNAKEOIL_CERT="/usr/share/ovmf/PkKek-1-snakeoil.pem"
    if [ ! -f "${SNAKEOIL_KEY}" ] || [ ! -f "${SNAKEOIL_CERT}" ]; then
        echo "ERROR: set IBITUS_UEFI_KEY and IBITUS_UEFI_CERT (OVMF snakeoil keypair not found)" >&2
        exit 1
    fi
    SNAKEOIL_TMP_KEY="$(mktemp)"
    chmod 600 "${SNAKEOIL_TMP_KEY}"
    openssl pkey -in "${SNAKEOIL_KEY}" -passin pass:snakeoil -out "${SNAKEOIL_TMP_KEY}"
    UEFI_SB_KEY="${SNAKEOIL_TMP_KEY}"
    UEFI_SB_CERT="${SNAKEOIL_CERT}"
fi

VM_ROOTFS="${WORK_DIR}/rootfs"
VM_OUT="${WORK_DIR}/out"
mkdir -p "${VM_ROOTFS}/usr/libexec/ibitus" "${VM_ROOTFS}/etc" "${VM_ROOTFS}/proc" \
    "${VM_ROOTFS}/sys" "${VM_ROOTFS}/dev" "${VM_ROOTFS}/tmp" "${VM_ROOTFS}/run" \
    "${VM_OUT}" "${TPM_STATE}"
chmod 0755 "${VM_ROOTFS}/usr" "${VM_ROOTFS}/usr/libexec" "${VM_ROOTFS}/usr/libexec/ibitus"
chmod 1777 "${VM_ROOTFS}/tmp"

cat > "${VM_ROOTFS}/etc/os-release" <<'EOF'
NAME="IbitusOS"
ID=ibitus
VERSION_ID=0.3.0-caps-e2e
EOF
chmod 0644 "${VM_ROOTFS}/etc/os-release"

cat > "${WORK_DIR}/kernel_caps_init.c" <<'EOF'
// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <unistd.h>

/* Minimal Linux UAPI NETLINK_ROUTE definitions (keeps musl-gcc build header-independent). */
#define IB_NETLINK_ROUTE 0
#define IB_RTM_NEWLINK 16
#define IB_NLMSG_ERROR 2
#define IB_NLM_F_REQUEST 0x01
#define IB_NLM_F_ACK 0x04
#define IB_NLM_F_EXCL 0x200
#define IB_NLM_F_CREATE 0x400
#define IB_IFLA_IFNAME 3
#define IB_IFLA_LINK 5
#define IB_IFLA_LINKINFO 18
#define IB_IFLA_INFO_KIND 1
#define IB_IFLA_INFO_DATA 2
#define IB_IFLA_VLAN_ID 1
#define IB_IFLA_BOND_MODE 1
#define IB_IFLA_VRF_TABLE 1
#define IB_VETH_INFO_PEER 1

#define IB_NLMSG_ALIGNTO 4U
#define IB_NLMSG_ALIGN(len) (((len) + IB_NLMSG_ALIGNTO - 1U) & ~(IB_NLMSG_ALIGNTO - 1U))
#define IB_NLMSG_HDRLEN ((int)IB_NLMSG_ALIGN(sizeof(struct ib_nlmsghdr)))
#define IB_NLMSG_LENGTH(len) ((len) + (size_t)IB_NLMSG_HDRLEN)
#define IB_NLMSG_DATA(nlh) ((void *)((unsigned char *)(nlh) + IB_NLMSG_HDRLEN))
#define IB_RTA_ALIGNTO 4U
#define IB_RTA_ALIGN(len) (((len) + IB_RTA_ALIGNTO - 1U) & ~(IB_RTA_ALIGNTO - 1U))
#define IB_RTA_LENGTH(len) (IB_RTA_ALIGN(sizeof(struct ib_rtattr)) + (len))
#define IB_RTA_DATA(rta) ((void *)((unsigned char *)(rta) + IB_RTA_LENGTH(0)))

struct ib_sockaddr_nl {
    sa_family_t nl_family;
    unsigned short nl_pad;
    uint32_t nl_pid;
    uint32_t nl_groups;
};

struct ib_nlmsghdr {
    uint32_t nlmsg_len;
    uint16_t nlmsg_type;
    uint16_t nlmsg_flags;
    uint32_t nlmsg_seq;
    uint32_t nlmsg_pid;
};

struct ib_nlmsgerr {
    int error;
    struct ib_nlmsghdr msg;
};

struct ib_ifinfomsg {
    unsigned char ifi_family;
    unsigned char __ifi_pad;
    unsigned short ifi_type;
    int ifi_index;
    unsigned int ifi_flags;
    unsigned int ifi_change;
};

struct ib_rtattr {
    unsigned short rta_len;
    unsigned short rta_type;
};

#ifndef BPF_FS_MAGIC
#define BPF_FS_MAGIC 0xcafe4a11UL
#endif
#ifndef SYS_landlock_create_ruleset
#define SYS_landlock_create_ruleset 444
#endif
#ifndef LANDLOCK_CREATE_RULESET_VERSION
#define LANDLOCK_CREATE_RULESET_VERSION (1U << 0)
#endif

static void fail_exit(const char *msg) {
    printf("KERNEL_CAPS_FAIL: %s (errno=%d: %s)\n", msg, errno, strerror(errno));
    fflush(stdout);
    sync();
    reboot(RB_POWER_OFF);
    _exit(1);
}

static void mount_or_ok(const char *src, const char *dst, const char *fstype, unsigned long flags, const char *data) {
    (void)mkdir(dst, 0755);
    if (mount(src, dst, fstype, flags, data) != 0 && errno != EBUSY) {
        fail_exit(dst);
    }
}

static int read_file_buf(const char *path, char *buf, size_t cap) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }
    size_t total = 0;
    while (total + 1 < cap) {
        ssize_t n = read(fd, buf + total, cap - 1 - total);
        if (n <= 0) {
            break;
        }
        total += (size_t)n;
    }
    close(fd);
    buf[total] = '\0';
    return (int)total;
}

static void write_file_str(const char *path, const char *s) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        fail_exit(path);
    }
    size_t len = strlen(s);
    if (write(fd, s, len) != (ssize_t)len) {
        close(fd);
        fail_exit(path);
    }
    close(fd);
}

struct nl_req {
    struct ib_nlmsghdr nlh;
    struct ib_ifinfomsg ifm;
    unsigned char buf[512];
};

static struct ib_rtattr *rta_tail(struct nl_req *req) {
    return (struct ib_rtattr *)((unsigned char *)&req->nlh + IB_NLMSG_ALIGN(req->nlh.nlmsg_len));
}

static void rta_put(struct nl_req *req, unsigned short type, const void *data, size_t len) {
    size_t rlen = IB_RTA_LENGTH(len);
    size_t aligned = IB_RTA_ALIGN(rlen);
    if (IB_NLMSG_ALIGN(req->nlh.nlmsg_len) + aligned > sizeof(*req)) {
        fail_exit("netlink request overflow");
    }
    struct ib_rtattr *rta = rta_tail(req);
    rta->rta_type = type;
    rta->rta_len = (unsigned short)rlen;
    if (len > 0 && data != NULL) {
        memcpy(IB_RTA_DATA(rta), data, len);
    }
    req->nlh.nlmsg_len = (uint32_t)(IB_NLMSG_ALIGN(req->nlh.nlmsg_len) + aligned);
}

static size_t rta_nest_start(struct nl_req *req, unsigned short type) {
    size_t off = IB_NLMSG_ALIGN(req->nlh.nlmsg_len);
    rta_put(req, type, NULL, 0);
    return off;
}

static void rta_nest_end(struct nl_req *req, size_t off) {
    struct ib_rtattr *nest = (struct ib_rtattr *)((unsigned char *)&req->nlh + off);
    nest->rta_len = (unsigned short)(IB_NLMSG_ALIGN(req->nlh.nlmsg_len) - off);
}

static void nl_send_and_ack(int fd, struct nl_req *req, const char *label) {
    struct ib_sockaddr_nl sa;
    memset(&sa, 0, sizeof(sa));
    sa.nl_family = AF_NETLINK;
    if (sendto(fd, req, req->nlh.nlmsg_len, 0, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        fail_exit(label);
    }
    unsigned char resp[4096];
    ssize_t n = recv(fd, resp, sizeof(resp), 0);
    if (n < (ssize_t)sizeof(struct ib_nlmsghdr)) {
        fail_exit(label);
    }
    struct ib_nlmsghdr *rh = (struct ib_nlmsghdr *)resp;
    if (rh->nlmsg_type == IB_NLMSG_ERROR) {
        struct ib_nlmsgerr *err = (struct ib_nlmsgerr *)IB_NLMSG_DATA(rh);
        if (err->error != 0) {
            errno = -err->error;
            fail_exit(label);
        }
    }
}

static void assert_netdev_exists(const char *name) {
    char p[128];
    struct stat st;
    snprintf(p, sizeof(p), "/sys/class/net/%s", name);
    if (stat(p, &st) != 0 || !S_ISDIR(st.st_mode)) {
        fail_exit(p);
    }
}

static void init_newlink(struct nl_req *req, uint32_t seq, const char *ifname) {
    memset(req, 0, sizeof(*req));
    req->nlh.nlmsg_len = (uint32_t)IB_NLMSG_LENGTH(sizeof(struct ib_ifinfomsg));
    req->nlh.nlmsg_type = IB_RTM_NEWLINK;
    req->nlh.nlmsg_flags = IB_NLM_F_REQUEST | IB_NLM_F_ACK | IB_NLM_F_CREATE | IB_NLM_F_EXCL;
    req->nlh.nlmsg_seq = seq;
    req->ifm.ifi_family = AF_UNSPEC;
    rta_put(req, IB_IFLA_IFNAME, ifname, strlen(ifname) + 1);
}

static void test_netlink_interfaces(void) {
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, IB_NETLINK_ROUTE);
    if (fd < 0) {
        fail_exit("socket NETLINK_ROUTE");
    }
    struct ib_sockaddr_nl local;
    memset(&local, 0, sizeof(local));
    local.nl_family = AF_NETLINK;
    if (bind(fd, (struct sockaddr *)&local, sizeof(local)) != 0) {
        fail_exit("bind NETLINK_ROUTE");
    }

    struct nl_req req;
    size_t li, ld, peer;

    /* 1. veth0 <-> veth1 */
    init_newlink(&req, 1, "veth0");
    li = rta_nest_start(&req, IB_IFLA_LINKINFO);
    rta_put(&req, IB_IFLA_INFO_KIND, "veth", 5);
    ld = rta_nest_start(&req, IB_IFLA_INFO_DATA);
    peer = rta_nest_start(&req, IB_VETH_INFO_PEER);
    struct ib_ifinfomsg pifm;
    memset(&pifm, 0, sizeof(pifm));
    size_t poff = IB_NLMSG_ALIGN(req.nlh.nlmsg_len);
    if (poff + sizeof(pifm) > sizeof(req)) {
        fail_exit("veth peer overflow");
    }
    memcpy((unsigned char *)&req.nlh + poff, &pifm, sizeof(pifm));
    req.nlh.nlmsg_len = (uint32_t)(poff + IB_NLMSG_ALIGN(sizeof(pifm)));
    rta_put(&req, IB_IFLA_IFNAME, "veth1", 6);
    rta_nest_end(&req, peer);
    rta_nest_end(&req, ld);
    rta_nest_end(&req, li);
    nl_send_and_ack(fd, &req, "create veth0/veth1");
    assert_netdev_exists("veth0");
    assert_netdev_exists("veth1");

    /* 2. ibbond0 (802.3ad LACP = mode 4; avoids built-in default bond0) */
    init_newlink(&req, 2, "ibbond0");
    li = rta_nest_start(&req, IB_IFLA_LINKINFO);
    rta_put(&req, IB_IFLA_INFO_KIND, "bond", 5);
    ld = rta_nest_start(&req, IB_IFLA_INFO_DATA);
    uint8_t bond_mode = 4;
    rta_put(&req, IB_IFLA_BOND_MODE, &bond_mode, sizeof(bond_mode));
    rta_nest_end(&req, ld);
    rta_nest_end(&req, li);
    nl_send_and_ack(fd, &req, "create ibbond0");
    assert_netdev_exists("ibbond0");

    /* 3. ibbond0.100 (802.1Q VLAN 100 over ibbond0) */
    uint32_t bond_idx = if_nametoindex("ibbond0");
    if (bond_idx == 0) {
        fail_exit("if_nametoindex ibbond0");
    }
    init_newlink(&req, 3, "ibbond0.100");
    rta_put(&req, IB_IFLA_LINK, &bond_idx, sizeof(bond_idx));
    li = rta_nest_start(&req, IB_IFLA_LINKINFO);
    rta_put(&req, IB_IFLA_INFO_KIND, "vlan", 5);
    ld = rta_nest_start(&req, IB_IFLA_INFO_DATA);
    uint16_t vlan_id = 100;
    rta_put(&req, IB_IFLA_VLAN_ID, &vlan_id, sizeof(vlan_id));
    rta_nest_end(&req, ld);
    rta_nest_end(&req, li);
    nl_send_and_ack(fd, &req, "create ibbond0.100");
    assert_netdev_exists("ibbond0.100");

    /* 4. br0 (Linux bridge) */
    init_newlink(&req, 4, "br0");
    li = rta_nest_start(&req, IB_IFLA_LINKINFO);
    rta_put(&req, IB_IFLA_INFO_KIND, "bridge", 7);
    rta_nest_end(&req, li);
    nl_send_and_ack(fd, &req, "create br0");
    assert_netdev_exists("br0");

    /* 5. vrf0 (VRF table 100) */
    init_newlink(&req, 5, "vrf0");
    li = rta_nest_start(&req, IB_IFLA_LINKINFO);
    rta_put(&req, IB_IFLA_INFO_KIND, "vrf", 4);
    ld = rta_nest_start(&req, IB_IFLA_INFO_DATA);
    uint32_t vrf_table = 100;
    rta_put(&req, IB_IFLA_VRF_TABLE, &vrf_table, sizeof(vrf_table));
    rta_nest_end(&req, ld);
    rta_nest_end(&req, li);
    nl_send_and_ack(fd, &req, "create vrf0");
    assert_netdev_exists("vrf0");

    close(fd);
    printf("KERNEL_CAPS_NETLINK_OK\n");
}

static void wait_for_blkdev(const char *path) {
    struct stat st;
    for (int i = 0; i < 50; i++) {
        if (stat(path, &st) == 0 && S_ISBLK(st.st_mode)) {
            return;
        }
        usleep(100000);
    }
    fail_exit(path);
}

int main(void) {
    mount_or_ok("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount_or_ok("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount_or_ok("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, NULL);
    mount_or_ok("tmpfs", "/tmp", "tmpfs", MS_NOSUID | MS_NODEV, "size=64m");
    mount_or_ok("tmpfs", "/run", "tmpfs", MS_NOSUID | MS_NODEV, "size=32m");
    mount_or_ok("cgroup2", "/sys/fs/cgroup", "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount_or_ok("bpf", "/sys/fs/bpf", "bpf", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);

    /* 1. BTF CO-RE (/sys/kernel/btf/vmlinux) */
    struct stat st;
    if (stat("/sys/kernel/btf/vmlinux", &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 100000) {
        fail_exit("/sys/kernel/btf/vmlinux missing or too small");
    }
    printf("KERNEL_CAPS_BTF_OK size=%lld\n", (long long)st.st_size);

    /* 2. bpffs (/sys/fs/bpf) */
    struct statfs sfs;
    if (statfs("/sys/fs/bpf", &sfs) != 0 || (unsigned long)sfs.f_type != BPF_FS_MAGIC) {
        fail_exit("/sys/fs/bpf is not bpffs");
    }
    printf("KERNEL_CAPS_BPFFS_OK\n");

    /* 3. overlayfs over tmpfs */
    if (mkdir("/tmp/ovl", 0755) != 0) fail_exit("mkdir /tmp/ovl");
    if (mount("tmpfs", "/tmp/ovl", "tmpfs", MS_NOSUID | MS_NODEV, "size=16m") != 0) {
        fail_exit("mount tmpfs /tmp/ovl");
    }
    if (mkdir("/tmp/ovl/lower", 0755) != 0 ||
        mkdir("/tmp/ovl/upper", 0755) != 0 ||
        mkdir("/tmp/ovl/work", 0755) != 0 ||
        mkdir("/tmp/ovl/merged", 0755) != 0) {
        fail_exit("mkdir overlay dirs");
    }
    int lfd = open("/tmp/ovl/lower/a.txt", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (lfd < 0 || write(lfd, "lower-ok\n", 9) != 9) fail_exit("write lower/a.txt");
    close(lfd);
    if (mount("overlay", "/tmp/ovl/merged", "overlay", 0,
              "lowerdir=/tmp/ovl/lower,upperdir=/tmp/ovl/upper,workdir=/tmp/ovl/work") != 0) {
        fail_exit("mount overlayfs");
    }
    char ovl_buf[64];
    if (read_file_buf("/tmp/ovl/merged/a.txt", ovl_buf, sizeof(ovl_buf)) <= 0 ||
        strstr(ovl_buf, "lower-ok") == NULL) {
        fail_exit("read overlay merged/a.txt");
    }
    int wfd = open("/tmp/ovl/merged/b.txt", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (wfd < 0 || write(wfd, "upper-ok\n", 9) != 9) fail_exit("write merged/b.txt");
    close(wfd);
    if (stat("/tmp/ovl/upper/b.txt", &st) != 0 || !S_ISREG(st.st_mode)) {
        fail_exit("overlay upper/b.txt missing");
    }
    if (umount("/tmp/ovl/merged") != 0) fail_exit("umount overlay merged");
    if (umount("/tmp/ovl") != 0) fail_exit("umount /tmp/ovl");
    printf("KERNEL_CAPS_OVERLAY_OK\n");

    /* 4. NETLINK_ROUTE datacenter & CNI interfaces */
    test_netlink_interfaces();

    /* 5. Storage (NVMe, VirtIO-SCSI, XFS/ext4/erofs/fuse) */
    wait_for_blkdev("/dev/nvme0n1");
    wait_for_blkdev("/dev/sda");
    char fs_buf[4096];
    if (read_file_buf("/proc/filesystems", fs_buf, sizeof(fs_buf)) <= 0) {
        fail_exit("read /proc/filesystems");
    }
    const char *req_fs[] = { "overlay", "xfs", "ext4", "erofs", "fuse", NULL };
    for (int i = 0; req_fs[i] != NULL; i++) {
        if (strstr(fs_buf, req_fs[i]) == NULL) {
            fail_exit(req_fs[i]);
        }
    }
    printf("KERNEL_CAPS_STORAGE_OK\n");

    /* 6. PSI & cgroup v2 */
    char psi_buf[512];
    if (read_file_buf("/proc/pressure/cpu", psi_buf, sizeof(psi_buf)) <= 0) {
        fail_exit("/proc/pressure/cpu");
    }
    char cg_buf[512];
    if (read_file_buf("/sys/fs/cgroup/cgroup.controllers", cg_buf, sizeof(cg_buf)) <= 0) {
        fail_exit("/sys/fs/cgroup/cgroup.controllers");
    }
    printf("KERNEL_CAPS_PSI_CGROUP2_OK\n");

    /* 7. KSPP invariants (CONFIG_SECURITYFS is intentionally disabled; lockdown verified via cmdline + dmesg) */
    char buf[4096];
    if (read_file_buf("/proc/cmdline", buf, sizeof(buf)) <= 0 ||
        strstr(buf, "lockdown=integrity") == NULL ||
        strstr(buf, "lsm=landlock,lockdown,yama,bpf") == NULL ||
        strstr(buf, "cgroup_no_v1=all") == NULL) {
        fail_exit("cmdline invariants");
    }
    write_file_str("/proc/sys/kernel/io_uring_disabled", "2\n");
    if (read_file_buf("/proc/sys/kernel/io_uring_disabled", buf, sizeof(buf)) <= 0 ||
        buf[0] != '2') {
        fail_exit("io_uring_disabled=2");
    }
    errno = 0;
    if (stat("/bin/sh", &st) == 0 || errno != ENOENT) {
        fail_exit("/bin/sh unexpectedly present");
    }
    long landlock_abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (landlock_abi < 1) {
        fail_exit("landlock ABI < 1");
    }
    printf("KERNEL_CAPS_KSPP_OK landlock_abi=%ld\n", landlock_abi);
    printf("KERNEL_CAPS_E2E_PASS\n");
    fflush(stdout);
    sync();
    reboot(RB_POWER_OFF);
    return 0;
}
EOF

musl-gcc -Wall -Wextra -Werror -static -pie -Os "${WORK_DIR}/kernel_caps_init.c" -o "${VM_ROOTFS}/usr/libexec/ibitus/ipisd"
chmod 0755 "${VM_ROOTFS}/usr/libexec/ibitus/ipisd"
chmod -R go-w "${VM_ROOTFS}"

"${SCRIPT_DIR}/build-erofs-verity.sh" --allow-minimal-rootfs --rootfs-dir "${VM_ROOTFS}" --out-dir "${VM_OUT}" >/dev/null
"${SCRIPT_DIR}/build-uki-disk.sh" \
    --kernel "${KERNEL_IMG}" \
    --erofs "${VM_OUT}/ibitus-rootfs.erofs" \
    --verity "${VM_OUT}/ibitus-rootfs.verity" \
    --verity-env "${VM_OUT}/ibitus-rootfs.verity.env" \
    --uefi-key "${UEFI_SB_KEY}" \
    --uefi-cert "${UEFI_SB_CERT}" \
    --extra-cmdline "console=ttyS0,115200n8 loglevel=6" \
    --out-dir "${VM_OUT}" >/dev/null

NVME_IMG="${WORK_DIR}/nvme-test.raw"
SCSI_IMG="${WORK_DIR}/scsi-test.raw"
truncate -s 64M "${NVME_IMG}"
truncate -s 64M "${SCSI_IMG}"

cp -f "${OVMF_VARS_TEMPLATE}" "${TPM_STATE}/OVMF_VARS.fd"
chmod u+w "${TPM_STATE}/OVMF_VARS.fd"

TPM_SOCK="${TPM_STATE}/swtpm-sock"
swtpm socket --tpm2 --tpmstate "dir=${TPM_STATE}" --ctrl "type=unixio,path=${TPM_SOCK},terminate" --pid "file=${TPM_STATE}/swtpm.pid" --daemon
swtpm_ready=0
for _ in $(seq 1 100); do
    if [ -S "${TPM_SOCK}" ]; then
        swtpm_ready=1
        break
    fi
    sleep 0.05
done
if [ "${swtpm_ready}" -ne 1 ]; then
    echo "ERROR: swtpm failed to create control socket at '${TPM_SOCK}'" >&2
    exit 1
fi

start_ns="$(date +%s%N)"
qemu-system-x86_64 \
    -machine "q35,smm=on,accel=kvm" \
    -cpu host \
    -smp 2 \
    -m 1024 \
    -nographic \
    -no-reboot \
    -rtc base=utc \
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=raw,file=${TPM_STATE}/OVMF_VARS.fd" \
    -drive "if=virtio,format=raw,file=${VM_OUT}/ibitus-disk.img" \
    -drive "id=nvme0,if=none,format=raw,file=${NVME_IMG}" \
    -device "nvme,drive=nvme0,serial=ibitusnvme0" \
    -drive "id=scsi0,if=none,format=raw,file=${SCSI_IMG}" \
    -device "virtio-scsi-pci,id=scsi" \
    -device "scsi-hd,drive=scsi0,bus=scsi.0" \
    -device virtio-rng-pci \
    -chardev "socket,id=chrtpm,path=${TPM_SOCK}" \
    -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
    -device "tpm-crb,tpmdev=tpm0" \
    >"${SERIAL_LOG}" 2>&1 &
QEMU_PID=$!

deadline="$(ibitus_monotonic_deadline "${BOOT_TIMEOUT_SECS}")"
while kill -0 "${QEMU_PID}" 2>/dev/null; do
    if ibitus_before_deadline "${deadline}"; then
        sleep 0.2
    else
        echo "ERROR: QEMU kernel-caps E2E timed out after ${BOOT_TIMEOUT_SECS}s. Serial log:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done
wait "${QEMU_PID}" || true
QEMU_PID=""
end_ns="$(date +%s%N)"
stop_pid_file "${TPM_STATE}/swtpm.pid"

for marker in \
    "Kernel is locked down from command line" \
    "KERNEL_CAPS_BTF_OK" \
    "KERNEL_CAPS_BPFFS_OK" \
    "KERNEL_CAPS_OVERLAY_OK" \
    "KERNEL_CAPS_NETLINK_OK" \
    "KERNEL_CAPS_STORAGE_OK" \
    "KERNEL_CAPS_PSI_CGROUP2_OK" \
    "KERNEL_CAPS_KSPP_OK" \
    "KERNEL_CAPS_E2E_PASS"; do
    if ! grep -Fq "${marker}" "${SERIAL_LOG}"; then
        echo "ERROR: missing expected marker '${marker}' in ${SERIAL_LOG}:" >&2
        cat "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
done
if grep -Fq "Kernel panic" "${SERIAL_LOG}" || grep -Fq "KERNEL_CAPS_FAIL" "${SERIAL_LOG}"; then
    echo "ERROR: guest failure or Kernel panic in ${SERIAL_LOG}:" >&2
    cat "${SERIAL_LOG}" >&2 || true
    exit 1
fi

elapsed_ms="$(( (end_ns - start_ns) / 1000000 ))"
btf_line="$(grep -F 'KERNEL_CAPS_BTF_OK' "${SERIAL_LOG}" | tr -d '\r' | head -n 1)"
kspp_line="$(grep -F 'KERNEL_CAPS_KSPP_OK' "${SERIAL_LOG}" | tr -d '\r' | head -n 1)"
echo "  ${btf_line}"
echo "  ${kspp_line}"
echo "PASS [QEMU/KVM + OVMF Secure Boot + swtpm]: kernel capabilities E2E succeeded in ${elapsed_ms} ms!"
