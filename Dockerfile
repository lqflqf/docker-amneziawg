# syntax=docker/dockerfile:1

# Dockerfile for AmneziaWG on Alpine Linux with s6-overlay
# Multi-stage build: compile amneziawg-go, awg-tools and awgctl, then create
# the runtime image

# Upstream version defaults — override via --build-arg or CI. Each tag is
# pinned to the commit it pointed at when it was reviewed: a moved tag fails the
# build instead of shipping different code. An empty *_COMMIT (ad-hoc builds
# with a version override) skips that check.
ARG AMNEZIAWG_GO_VERSION=v3.1.20261221
ARG AMNEZIAWG_GO_COMMIT=1015ffbe5c7c17b1911521bdd9c8f63b8bfc5c11
ARG AMNEZIAWG_TOOLS_VERSION=v3.1.20260812
ARG AMNEZIAWG_TOOLS_COMMIT=ee0f0a9aa34ff0a0da4b3433b9512781cfe02843

# ============================================================================
# Stage 1: Compile amneziawg-go
# ============================================================================
# Digests pin the base images. All stages use the same Alpine branch,
# because the apk pins are for that branch. Dependabot bumps the patch and the
# digest. A person bumps the Alpine branch and the apk pins in one change.
FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS go-builder

ARG AMNEZIAWG_GO_VERSION
ARG AMNEZIAWG_GO_COMMIT
RUN apk add --no-cache git=2.56.1-r0 build-base=0.5-r4

WORKDIR /src
RUN git clone --branch ${AMNEZIAWG_GO_VERSION} --depth 1 https://github.com/amnezia-vpn/amneziawg-go.git . && \
  HEAD_COMMIT=$(git rev-parse HEAD) && \
  if [ -n "${AMNEZIAWG_GO_COMMIT}" ] && [ "${HEAD_COMMIT}" != "${AMNEZIAWG_GO_COMMIT}" ]; then \
    echo "amneziawg-go ${AMNEZIAWG_GO_VERSION} is ${HEAD_COMMIT}, expected ${AMNEZIAWG_GO_COMMIT}" >&2; exit 1; \
  fi
RUN CGO_ENABLED=1 go build -ldflags '-linkmode external -extldflags "-fno-PIC -static"' -v -o amneziawg-go

# ============================================================================
# Stage 2: Compile awg-tools from source
# ============================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS tools-builder

ARG AMNEZIAWG_TOOLS_VERSION
ARG AMNEZIAWG_TOOLS_COMMIT
RUN apk add --no-cache git=2.56.1-r0 build-base=0.5-r4 linux-headers=7.2.1-r0 bash=5.3.9-r2

WORKDIR /src
RUN git clone --branch ${AMNEZIAWG_TOOLS_VERSION} --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git . && \
  HEAD_COMMIT=$(git rev-parse HEAD) && \
  if [ -n "${AMNEZIAWG_TOOLS_COMMIT}" ] && [ "${HEAD_COMMIT}" != "${AMNEZIAWG_TOOLS_COMMIT}" ]; then \
    echo "amneziawg-tools ${AMNEZIAWG_TOOLS_VERSION} is ${HEAD_COMMIT}, expected ${AMNEZIAWG_TOOLS_COMMIT}" >&2; exit 1; \
  fi
WORKDIR /src/src
# Build awg binary and install awg-quick script
RUN make && \
    make install DESTDIR=/tools-install && \
    mkdir -p /tools-install/usr/bin && \
    cp /src/src/wg-quick/linux.bash /tools-install/usr/bin/awg-quick && \
    chmod +x /tools-install/usr/bin/awg-quick

# ============================================================================
# Stage 3: Build awgctl (this repository's Go code), after vet and unit tests
# ============================================================================
FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS awgctl-builder

WORKDIR /src
ENV CGO_ENABLED=0
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN go vet ./... && go test ./...
# VERSION is declared after the tests, so a new version does not rerun them.
ARG VERSION
RUN go build -trimpath -ldflags "-s -w -X github.com/lqflqf/docker-amneziawg/internal/cli.Version=${VERSION:-dev}" \
    -o /awgctl ./cmd/awgctl

# ============================================================================
# Stage 4: Runtime image: Alpine + Alpine's s6-overlay package
# ============================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

ARG AMNEZIAWG_GO_VERSION
ARG AMNEZIAWG_GO_COMMIT
ARG AMNEZIAWG_TOOLS_VERSION
ARG AMNEZIAWG_TOOLS_COMMIT
# CI's metadata-action also sets source/title/url/revision; these cover local
# builds.
LABEL org.opencontainers.image.title="docker-amneziawg"
LABEL maintainer="lqflqf"
LABEL org.opencontainers.image.authors="lqflqf"
LABEL org.opencontainers.image.vendor="lqflqf"
LABEL org.opencontainers.image.source="https://github.com/lqflqf/docker-amneziawg"
LABEL org.opencontainers.image.url="https://github.com/lqflqf/docker-amneziawg"
LABEL org.opencontainers.image.documentation="https://github.com/lqflqf/docker-amneziawg#readme"
LABEL org.opencontainers.image.description="AmneziaWG VPN container (amneziawg-tools ${AMNEZIAWG_TOOLS_VERSION}, amneziawg-go ${AMNEZIAWG_GO_VERSION})"
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.version="${AMNEZIAWG_TOOLS_VERSION}"

# s6-overlay 3.2+ already waits forever when S6_CMD_WAIT_FOR_SERVICES_MAXTIME
# is unset; it is set to make that explicit: a limit would fail stage 2 while
# init-amneziawg-config (IP detection) or svc-amneziawg (retries) still runs.
ENV HOME="/root" \
  TERM="xterm" \
  S6_CMD_WAIT_FOR_SERVICES_MAXTIME="0" \
  S6_VERBOSITY="1"

RUN \
  echo "**** install s6-overlay (whole stack pinned) ****" && \
  apk add --no-cache \
    execline=2.10.0.0-r0 \
    s6=2.15.1.1-r0 \
    s6-linux-init=1.2.0.2-r1 \
    s6-linux-utils=2.6.4.1-r1 \
    s6-overlay=3.2.3.2-r0 \
    s6-overlay-helpers=0.1.2.2-r1 \
    s6-portable-utils=2.3.1.2-r1 \
    s6-rc=0.8.0.2-r0 \
    skalibs-libs=2.16.0.0-r0 && \
  echo "**** install dependencies ****" && \
  apk add --no-cache \
    bash=5.3.9-r2 \
    ca-certificates-bundle=20261020-r0 \
    dnsmasq=2.93-r0 \
    grep=3.12-r0 \
    iproute2=7.3.0-r0 \
    iptables=1.8.13-r0 \
    ip6tables=1.8.13-r0 \
    iputils=20250605-r2 \
    kmod=34.4-r0 \
    libcap-utils=2.78-r1 \
    nftables=1.1.7-r1 \
    shadow=4.20.5-r0 && \
  echo "**** create abc user, the owner of /config (PUID/PGID are applied at start) ****" && \
  groupadd -g 911 abc && \
  useradd -u 911 -g abc -G users -d /config -s /bin/false -M abc && \
  mkdir -p /config && \
  echo "**** cleanup ****" && \
  rm -rf \
    /tmp/*

# Copy compiled binaries from builder stages
COPY --from=go-builder /src/amneziawg-go /usr/bin/
COPY --from=tools-builder /tools-install/usr/bin/awg /usr/bin/
COPY --from=tools-builder /tools-install/usr/bin/awg-quick /usr/bin/
COPY --from=awgctl-builder /awgctl /usr/local/bin/awgctl

RUN chmod +x /usr/bin/awg /usr/bin/awg-quick /usr/bin/amneziawg-go /usr/local/bin/awgctl

# BUILD_DATE and VERSION change on every build. Declare them only here: each
# RUN after an ARG depends on it, so an earlier ARG would make the package
# layers above miss the cache.
ARG BUILD_DATE
ARG VERSION
LABEL build_version="AmneziaWG version:- ${VERSION} Build-date:- ${BUILD_DATE}"

# write build version info (ash with pipefail for the pipe, hadolint DL4006)
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
RUN \
  printf "AmneziaWG version: ${VERSION}\nBuild-date: ${BUILD_DATE}\namneziawg-tools: ${AMNEZIAWG_TOOLS_VERSION} (${AMNEZIAWG_TOOLS_COMMIT:-unpinned})\namneziawg-go: ${AMNEZIAWG_GO_VERSION} (${AMNEZIAWG_GO_COMMIT:-unpinned})\ns6: %s\n" \
    "$(apk info -v 2>/dev/null | grep -E '^(s6-overlay|s6|s6-rc|s6-linux-init)-[0-9]' | sort | tr '\n' ' ' | sed 's/ $//')" > /build_version

# add local files
COPY /root /

# Healthy while wg0 is up and dnsmasq answers on the tunnel address. Docker
# does not restart unhealthy containers by itself; this is a signal for
# monitoring.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD ["/usr/local/bin/awgctl", "health"]

# ports and volumes
EXPOSE 51820/udp

# Setting ENTRYPOINT also clears alpine's inherited CMD ["/bin/sh"]; a CMD
# would make /init stop the container when it exits.
ENTRYPOINT ["/init"]
