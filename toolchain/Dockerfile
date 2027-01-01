# SPDX-License-Identifier: Apache-2.0
# Reproducible container build toolchain for Monangar (IbitusOS Image Factory).
FROM rust:1.100.1-slim-trixie@sha256:ad7ede69a91f2774ba938f9beeb7971568f056854f269b7be7b27cfb4d72062e AS rust-toolchain

RUN rustup target add x86_64-unknown-linux-musl

FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

ENV DEBIAN_FRONTEND=noninteractive \
    RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH="/usr/local/cargo/bin:${PATH}"

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bc=1.07.1-4build1 \
        bison=2:3.8.2+dfsg-1ubuntu0.26.04.1 \
        build-essential=12.12ubuntu2.26.04.2 \
        ca-certificates=20261130ubuntu0.26.04.1 \
        cmake=4.2.3-2ubuntu2 \
        cosign=2.6.2-1 \
        cryptsetup-bin=2:2.8.4-1ubuntu4 \
        curl=8.18.0-1ubuntu2.9 \
        dosfstools=4.2-1.2build1 \
        e2fsprogs=1.47.2-3ubuntu4 \
        erofs-utils=1.9.1-1 \
        fdisk=2.41.3-3ubuntu2.4 \
        file=1:5.46-5build2 \
        flex=2.6.4-8.2build2 \
        git=1:2.53.0-1ubuntu1.2 \
        gpgv=2.4.8-4ubuntu3.2 \
        libelf-dev=0.194-4 \
        libssl-dev=3.5.5-1ubuntu3.8 \
        mtools=4.0.49-1 \
        musl-tools=1.2.5-3build1 \
        openssl=3.5.5-1ubuntu3.8 \
        ovmf=2025.11-3ubuntu7.4 \
        pahole=1.31-2ubuntu1 \
        protobuf-compiler=3.21.12-15ubuntu1.1 \
        python3=3.14.3-0ubuntu2 \
        python3-cryptography=46.0.5-1ubuntu2.2 \
        python3-pefile=2024.8.26-2.1 \
        qemu-system-x86=1:10.2.1+ds-1ubuntu3.4 \
        sbsigntool=0.9.4-3.1ubuntu9 \
        shellcheck=0.11.0-2 \
        squashfs-tools=1:4.7.5-1 \
        swtpm=0.10.1+ds-1ubuntu3 \
        swtpm-tools=0.10.1+ds-1ubuntu3 \
        systemd-boot-efi=259.9-0ubuntu0.1 \
        systemd-ukify=259.9-0ubuntu0.1 \
        xz-utils=5.8.3-1ubuntu0.1 \
        zstd=1.5.7+dfsg-3ubuntu0.1 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 ibitus \
    && useradd --uid 10001 --gid 10001 --create-home --shell /bin/bash ibitus \
    && mkdir -p /workspace \
    && chown 10001:10001 /workspace

COPY --from=rust-toolchain /usr/local/rustup /usr/local/rustup
COPY --from=rust-toolchain /usr/local/cargo /usr/local/cargo

WORKDIR /workspace
USER 10001:10001
