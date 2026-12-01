FROM debian:trixie
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      fdisk parted e2fsprogs dosfstools util-linux jq openssl ca-certificates \
      xz-utils coreutils procps kmod cpio zstd initramfs-tools-core lz4 \
    && rm -rf /var/lib/apt/lists/*
