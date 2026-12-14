# SPDX-License-Identifier: Apache-2.0
# Reproducible container build toolchain for Monangar (IbitusOS Image Factory).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bc \
        bison \
        build-essential \
        ca-certificates \
        cryptsetup-bin \
        dosfstools \
        erofs-utils \
        fdisk \
        flex \
        libelf-dev \
        libssl-dev \
        mtools \
        ovmf \
        qemu-system-x86 \
        sbsigntool \
        shellcheck \
        squashfs-tools \
        swtpm \
        systemd-ukify \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 ibitus \
    && useradd --uid 10001 --gid 10001 --create-home --shell /bin/bash ibitus

WORKDIR /workspace
USER ibitus
