# SPDX-License-Identifier: Apache-2.0
# Reproducible container build toolchain for Monangar (IbitusOS Image Factory).
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bc \
        bison \
        build-essential \
        ca-certificates \
        cargo \
        cryptsetup-bin \
        curl \
        dosfstools \
        e2fsprogs \
        erofs-utils \
        fdisk \
        flex \
        gpgv \
        libelf-dev \
        libssl-dev \
        mtools \
        musl-tools \
        openssl \
        ovmf \
        protobuf-compiler \
        python3 \
        python3-pefile \
        qemu-system-x86 \
        rustc \
        sbsigntool \
        shellcheck \
        squashfs-tools \
        swtpm \
        systemd-boot-efi \
        systemd-ukify \
        xz-utils \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 ibitus \
    && useradd --uid 10001 --gid 10001 --create-home --shell /bin/bash ibitus

WORKDIR /workspace
USER ibitus
