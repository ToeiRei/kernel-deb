# kernel-deb build image: Debian 13, upstream ccache, official LLVM, signing tools.
FROM debian:13

# Use the local apt mirror (sources.list + stargazer.auth) only when asked: make build USE_LOCAL_MIRROR=true
ARG USE_LOCAL_MIRROR=false
# Native x86_64 by default; arm64 for the cross image
ARG TARGET_ARCH=x86_64
ARG CROSS_COMPILE_PREFIX=
# Hash of the files the image is built from; 'make check-image' compares it to decide on rebuilds
ARG IMAGE_HASH=unknown

# ccache from upstream (Debian's is too old for us); release archives are minisign-signed.
ARG CCACHE_VERSION=4.14.4
ARG CCACHE_MINISIGN_KEY=RWQX7yXbBedVfI4PNx6FLdFXu9GHUFsr28s4BVGxm4BeybtnX3P06saF
# Official LLVM packages from apt.llvm.org, signed with this key
ARG LLVM_KEY_FINGERPRINT=6084F3CF814B57C1CF12EFD515CF4D18AF4F7421

ENV DEBIAN_FRONTEND=noninteractive
ENV LLVM_VERSION=22

LABEL kernel-deb.hash=${IMAGE_HASH}

# CA certificates come from the default (signed) Debian sources first, so the
# HTTPS mirror works without turning off certificate checks.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && \
    rm -rf /var/lib/apt/lists/*

COPY sources.list /tmp/sources.list
COPY stargazer.auth /tmp/stargazer.auth
RUN if [ "$USE_LOCAL_MIRROR" = "true" ]; then \
      echo "Using local apt mirror configuration"; \
      rm -f /etc/apt/sources.list.d/* && \
      cp /tmp/sources.list /etc/apt/sources.list && \
      mkdir -p /etc/apt/auth.conf.d && \
      cp /tmp/stargazer.auth /etc/apt/auth.conf.d/stargazer && \
      chmod 600 /etc/apt/auth.conf.d/stargazer; \
    fi; \
    rm -f /tmp/sources.list /tmp/stargazer.auth

RUN apt-get update && apt-get install -y --no-install-recommends \
      lsb-release wget gnupg2 curl jq xz-utils zstd build-essential \
      bc kmod cpio flex libncurses-dev libelf-dev libssl-dev libdw-dev openssl \
      dwarves bison cmake bash libzstd-dev libxxhash-dev rsync file \
      debhelper git ruby ruby-dev rubygems perl-base equivs zip unzip python3 \
      sbsigntool minisign tzdata && \
    rm -rf /var/lib/apt/lists/*

# Cross toolchain for non-native targets
RUN if [ "$TARGET_ARCH" = "arm64" ]; then \
      dpkg --add-architecture arm64 && apt-get update && \
      apt-get install -y --no-install-recommends \
        gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu libssl-dev:arm64 libelf-dev:arm64 && \
      rm -rf /var/lib/apt/lists/*; \
    elif [ "$TARGET_ARCH" != "x86_64" ]; then \
      echo "Cross compilation for $TARGET_ARCH is not supported" && exit 1; \
    fi

# LLVM from apt.llvm.org with a pinned, verified signing key (no insecure apt settings)
RUN curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key -o /tmp/llvm.key && \
    gpg --show-keys --with-colons /tmp/llvm.key | grep -q "^fpr:::::::::${LLVM_KEY_FINGERPRINT}:" && \
    gpg --dearmor -o /usr/share/keyrings/llvm.gpg /tmp/llvm.key && rm /tmp/llvm.key && \
    echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] https://apt.llvm.org/trixie/ llvm-toolchain-trixie-${LLVM_VERSION} main" \
      > /etc/apt/sources.list.d/llvm.list && \
    apt-get update && apt-get install -y --no-install-recommends \
      clang-${LLVM_VERSION} lld-${LLVM_VERSION} llvm-${LLVM_VERSION} && \
    rm -rf /var/lib/apt/lists/* && \
    for bin in clang clang++ ld.lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip; do \
      [ -x "/usr/bin/${bin}-${LLVM_VERSION}" ] && \
        update-alternatives --install /usr/bin/$bin $bin /usr/bin/${bin}-${LLVM_VERSION} 100; \
    done; true

# ccache from upstream source, signature-checked
RUN cd /tmp && \
    curl -fsSLO https://github.com/ccache/ccache/releases/download/v${CCACHE_VERSION}/ccache-${CCACHE_VERSION}.tar.gz && \
    curl -fsSLO https://github.com/ccache/ccache/releases/download/v${CCACHE_VERSION}/ccache-${CCACHE_VERSION}.tar.gz.minisig && \
    minisign -P "${CCACHE_MINISIGN_KEY}" -Vm ccache-${CCACHE_VERSION}.tar.gz && \
    tar xzf ccache-${CCACHE_VERSION}.tar.gz && \
    cmake -S ccache-${CCACHE_VERSION} -B ccache-build \
          -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_SYSCONFDIR=/etc \
          -DREDIS_STORAGE_BACKEND=OFF -DHTTP_STORAGE_BACKEND=OFF -DENABLE_TESTING=OFF && \
    cmake --build ccache-build -j"$(nproc)" && cmake --install ccache-build && \
    rm -rf /tmp/ccache-* && \
    ccache --version | head -n1 | grep -q "ccache version ${CCACHE_VERSION}"

# ccache: persistent cache on the /ccache mount; hits survive new source paths and image rebuilds
ENV CCACHE_DIR=/ccache \
    CCACHE_BASEDIR=/build \
    CCACHE_NOHASHDIR=1 \
    CCACHE_COMPILERCHECK=content

# packagecloud CLI and GitHub CLI
RUN gem install package_cloud && \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /usr/share/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list && \
    apt-get update && apt-get install -y --no-install-recommends gh && \
    rm -rf /var/lib/apt/lists/*

RUN mkdir -p /build /config /release /patches /ccache /keys

COPY kbuild2.sh /usr/local/bin/kbuild2
COPY test_enrich_diff.sh /dockerbuild/test_enrich_diff.sh
RUN chmod +x /usr/local/bin/kbuild2 /dockerbuild/test_enrich_diff.sh

WORKDIR /build
ENV ARCH=${TARGET_ARCH}
ENV CROSS_COMPILE=${CROSS_COMPILE_PREFIX}

ENTRYPOINT ["/usr/local/bin/kbuild2"]
