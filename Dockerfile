# syntax=docker/dockerfile:1.4

# Build arguments for base images
ARG BUILDER_BASE=ubuntu
ARG BUILDER_TAG=26.04
ARG RUNTIME_BASE=${BUILDER_BASE}
ARG RUNTIME_TAG=${BUILDER_TAG}

# Version arguments with sensible defaults
# Override these at build time: docker build --build-arg SNORT_VERSION=3.1.75.0
ARG SNORT_VERSION=latest
ARG SNORT_COMMIT=
ARG BASE_DIGEST=
ARG LIBDAQ_RELEASE=v3.0.29.0-10
ARG LIBML_VERSION=0e9247c074330d6df0703ffa78e5a2a32854fb4c
ARG ODP_VERSION=33380

# ==============================================================================
# Builder Stage - Compile Snort3 and dependencies
# ==============================================================================
FROM ${BUILDER_BASE}:${BUILDER_TAG}${BASE_DIGEST} AS daq
ARG LIBDAQ_RELEASE
ARG LIBDAQ_CHECKSUM_SHA256
COPY scripts/fetch-daq.sh /fetch-daq.sh
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates && sh /fetch-daq.sh "$LIBDAQ_RELEASE" "$LIBDAQ_CHECKSUM_SHA256"

FROM ${BUILDER_BASE}:${BUILDER_TAG}${BASE_DIGEST} AS builder

# OCI standard annotations
LABEL org.opencontainers.image.authors="datmanslo"
LABEL org.opencontainers.image.description="Snort3 IDS/IPS Builder Stage"
LABEL org.opencontainers.image.source="https://github.com/datmanslo/ubuntu-snort3"
LABEL stage="builder"

ENV DEBIAN_FRONTEND=noninteractive \
    PREFIX_DIR=/usr/local \
    LD_LIBRARY_PATH=/usr/local/lib:/usr/local/lib64 \
    CC=/usr/bin/gcc \
    CXX=/usr/bin/g++ \
    CFLAGS="-O3" \
    CXXFLAGS="-fno-rtti -O3" \
    CPPFLAGS="-O3"

# Install build dependencies with cache mount for faster rebuilds
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    apt-get update && \
    apt-get install --no-install-recommends --no-install-suggests -y \
        asciidoc \
        autoconf \
        automake \
        bison \
        build-essential \
        ca-certificates \
        checkinstall \
        cmake \
        curl \
        dblatex \
        flex \
        g++ \
        gawk \
        gdb \
        git \
        libcpputest-dev \
        libdumbnet-dev \
        libfl-dev \
        libflatbuffers-dev \
        libhwloc-dev \
        libhyperscan-dev \
        libjemalloc-dev \
        libluajit-5.1-dev \
        liblzma-dev \
        libmnl-dev \
        libnetfilter-queue-dev \
        libpcap-dev \
        libpcre2-dev \
        libsafec-dev \
        libssl-dev \
        libtirpc-dev \
        libtool \
        libunwind-dev \
        make \
        nano \
        pkg-config \
        uuid-dev \
        vim \
        w3m \
        wget \
        zlib1g-dev

# Build arguments passed to this stage
ARG SNORT_VERSION
ARG LIBDAQ_RELEASE
ARG LIBML_VERSION
ARG ODP_VERSION
ARG PREFIX_DIR=/usr/local

# ==============================================================================
# Build libml (Machine Learning library for Snort3)
# ==============================================================================
WORKDIR /tmp/libml_src
RUN git clone https://github.com/snort3/libml.git && \
    cd libml && \
    if [ "${LIBML_VERSION}" != "main" ] && [ "${LIBML_VERSION}" != "latest" ]; then \
        git checkout "${LIBML_VERSION}"; \
    fi && \
    ./configure.sh --prefix="${PREFIX_DIR}" && \
    cd build && \
    make -j$(nproc --ignore=1) install && \
    ldconfig

# ==============================================================================
# Build libdaq (Data Acquisition library)
# ==============================================================================
RUN --mount=from=daq,source=/packages,target=/packages apt-get update && apt-get install -y /packages/*.deb && pkg-config --modversion libdaq

# ==============================================================================
# Build Snort3
# CI 55 (48719319249), f7b5f9787c0c5b260ddd195838e86bdb977cc166:
# debug extraction failed on both native architectures; retain DWARF for validation.
# Phases 1–2 owner accepted; next validate debug candidate before publication.
# ==============================================================================
ARG SNORT_COMMIT
COPY scripts/apply-patches.sh /apply-patches.sh
COPY patches/ /patches/
WORKDIR /tmp/snort_src
RUN git clone https://github.com/snort3/snort3.git && \
    cd snort3 && \
    if [ -n "${SNORT_COMMIT}" ]; then \
        git checkout --detach "${SNORT_COMMIT}" && echo "${SNORT_VERSION}" > /tmp/snort_version.txt; \
    elif [ "${SNORT_VERSION}" = "latest" ]; then \
        ACTUAL_VERSION=$(git describe --tags --abbrev=0) && \
        git checkout "${ACTUAL_VERSION}" && \
        echo "${ACTUAL_VERSION}" > /tmp/snort_version.txt; \
    elif [ "${SNORT_VERSION}" != "main" ]; then \
        git checkout "${SNORT_VERSION}" && \
        echo "${SNORT_VERSION}" > /tmp/snort_version.txt; \
    else \
        git describe --tags --always > /tmp/snort_version.txt; \
    fi && \
    bash /apply-patches.sh "$(cat /tmp/snort_version.txt)" && \
    ./configure_cmake.sh \
        --prefix="${PREFIX_DIR}" \
        --build-type=RelWithDebInfo \
        --enable-jemalloc-static \
        --enable-luajit-static \
        --disable-gdb \
        --enable-shell \
        --enable-tsc-clock \
        --enable-unit-tests \
        --enable-hardened-build \
        --disable-static-daq \
        --disable-docs \
        --enable-large-pcap && \
    cd build && \
    make -j$(nproc --ignore=1) && CTEST_OUTPUT_ON_FAILURE=1 make -j$(nproc --ignore=1) check && ctest -N | grep -E 'Total Tests: [1-9][0-9]*' && make install

# Preserve licensing notices from the exact source trees used for this build.
RUN set -eu; \
    mkdir -p /usr/local/share/snort-source-licenses; \
    for component in snort3 libml; do \
      case "$component" in snort3) src=/tmp/snort_src/snort3;; libml) src=/tmp/libml_src/libml;; esac; \
      dest="/usr/local/share/snort-source-licenses/$component"; \
      mkdir -p "$dest"; \
      git -C "$src" rev-parse HEAD > "$dest/source-revision"; \
      git -C "$src" ls-files -z | (cd "$src" && xargs -0 -r sh -c 'for p do case "${p##*/}" in LICENSE*|COPYING*|COPYRIGHT*|NOTICE*|License*|Copyright*) if test -f "$p"; then cp --parents "$p" "$0"; fi;; esac; done' "$dest"); \
      test "$(find "$dest" -type f ! -name source-revision | wc -l)" -gt 0; \
    done

# ==============================================================================
# Download and install OpenAppID
# ==============================================================================
WORKDIR /tmp
RUN wget "https://snort.org/downloads/openappid/${ODP_VERSION}" -O odp.tgz && \
    mkdir -p "${PREFIX_DIR}/etc/snort/" && \
    tar -xzvf odp.tgz -C "${PREFIX_DIR}/etc/snort/" && \
    rm -f odp.tgz

# ==============================================================================
# Runtime Stage - Minimal image with only runtime dependencies
# ==============================================================================
FROM ${RUNTIME_BASE}:${RUNTIME_TAG}${BASE_DIGEST} AS runtime
ARG SNORT_VERSION
ARG LIBDAQ_RELEASE

# OCI standard annotations
# Note: When SNORT_VERSION=latest, the actual version is resolved during build
# and stored in /usr/local/etc/snort/version.txt
LABEL org.opencontainers.image.authors="datmanslo"
LABEL org.opencontainers.image.title="Snort3"
LABEL org.opencontainers.image.description="Snort3 Network Intrusion Detection System"
LABEL org.opencontainers.image.version="${SNORT_VERSION}"
LABEL org.opencontainers.image.source="https://github.com/datmanslo/ubuntu-snort3"
LABEL org.opencontainers.image.url="https://github.com/datmanslo/ubuntu-snort3"
LABEL org.opencontainers.image.vendor="datmanslo"

ENV DEBIAN_FRONTEND=noninteractive \
    LUA_PATH=/usr/local/include/snort/lua/\?.lua\;\; \
    LD_LIBRARY_PATH=/usr/local/lib:/usr/local/lib64 \
    PREFIX_DIR=/usr/local

# Refresh Ubuntu security fixes in the final image. Snort is the entrypoint
# and does not use the optional Pebble service manager from the base.
RUN apt-get update && \
    apt-get -y --no-install-recommends upgrade && \
    if dpkg-query -W -f='${db:Status-Status}' pebble 2>/dev/null | grep -qx installed; then \
        apt-get purge -y pebble; \
    elif ! dpkg-query -S /usr/bin/pebble >/dev/null 2>&1; then \
        rm -f /usr/bin/pebble; \
    fi && rm -rf /var/lib/apt/lists/*

# Install runtime dependencies only
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        libdumbnet1 \
        libhwloc15 \
        libhyperscan5 \
        libmnl0 \
        libnuma1 \
        libpcre2-8-0 \
        libpcap0.8t64 \
        libsafec3 \
        libssl3t64 \
        libunwind8

RUN --mount=from=daq,source=/packages,target=/packages apt-get update && apt-get install -y /packages/libdaq3_*.deb /packages/libdaq3-modules_*.deb && rm -rf /var/lib/apt/lists/*

# Copy compiled binaries and libraries from builder
COPY --from=builder ${PREFIX_DIR}/etc ${PREFIX_DIR}/etc
COPY --from=builder ${PREFIX_DIR}/include ${PREFIX_DIR}/include
COPY --from=builder ${PREFIX_DIR}/lib ${PREFIX_DIR}/lib
COPY --from=builder ${PREFIX_DIR}/bin ${PREFIX_DIR}/bin
COPY --from=builder /usr/local/share/snort-source-licenses /usr/share/snort-source-licenses

# Copy version information for reference
COPY --from=builder /tmp/snort_version.txt ${PREFIX_DIR}/etc/snort/version.txt

# Update dynamic linker cache
RUN ldconfig && mkdir -p /usr/local/lib && ln -s "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$(dpkg --print-architecture)" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" /usr/local/lib/daq && snort --version && snort --daq-dir /usr/local/lib/daq --daq-list > /tmp/daq-list && cat /tmp/daq-list && for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/daq-list || exit 1; done
COPY --from=daq /packages/build-info.txt /usr/local/etc/snort/libdaq-build-info.txt

# Snort runs as the entrypoint
ENTRYPOINT ["/usr/local/bin/snort"]

# Default to showing help/version (can be overridden)
CMD ["--version"]
