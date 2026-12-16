# Everything needed to build Hinoki for iOS on Linux, except Apple's SDK (see README.md).
FROM docker.io/library/swift:6.4-noble

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    autoconf automake autoconf-archive bison ca-certificates ccache cmake curl file flex git \
    glslang-tools libtool llvm make ninja-build patch perl pkg-config python3 python3-pil rsync \
    tar unzip xz-utils zip \
    && rm -rf /var/lib/apt/lists/*

# xtool turns the Xcode download into an SDK that clang and swiftc can use on Linux
ARG XTOOL_VERSION=1.24.0
RUN curl -fsSL -o /tmp/xtool "https://github.com/xtool-org/xtool/releases/download/${XTOOL_VERSION}/xtool-$(uname -m).AppImage" \
    && chmod +x /tmp/xtool && cd /opt && /tmp/xtool --appimage-extract > /dev/null && mv squashfs-root xtool \
    && chmod -R a+rX /opt/xtool && ln -s /opt/xtool/AppRun /usr/local/bin/xtool && rm /tmp/xtool
