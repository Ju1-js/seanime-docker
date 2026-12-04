# syntax=docker/dockerfile:1.4

# UI Builder
FROM --platform=$BUILDPLATFORM oven/bun:1-slim AS ui-builder
WORKDIR /tmp/build
COPY --link src/seanime-web/package.json src/seanime-web/package-lock.json* ./
RUN --mount=type=cache,target=/root/.bun/install/cache \
    bun install
COPY --link src/seanime-web ./
ENV NODE_ENV=production
RUN bun run build

# Go Builder
FROM --platform=$BUILDPLATFORM golang:alpine AS go-builder
ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
WORKDIR /tmp/build
COPY --link src/go.mod src/go.sum ./
RUN go mod download
COPY --link src/ .

COPY --link scripts/patch-deps.go ./patch-deps.go
RUN go get golang.org/x/mod/semver && \
    go run patch-deps.go

COPY --from=ui-builder --link /tmp/build/out /tmp/build/web
RUN --mount=type=cache,target=/root/.cache/go-build \
    export CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH && \
    if [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then export GOARM=7; fi && \
    go build -tags timetzdata -o seanime -trimpath -ldflags="-s -w"

FROM --platform=$TARGETPLATFORM alpine:3.25 AS os-base
RUN sed -i -e 's/^#\s*\(.*\/\)community/\1community/' /etc/apk/repositories && \
    apk upgrade --no-cache && \
    apk add --no-cache \
    ca-certificates \
    tzdata \
    zlib \
    expat \
    libpng && \
    addgroup -S seanime -g 1000 && \
    adduser -S seanime -G seanime -u 1000 -h /home/seanime && \
    mkdir -p /home/seanime/.config/Seanime && \
    chown -R seanime:seanime /home/seanime

WORKDIR /app

FROM os-base AS media-package-builder
RUN apk add --update-cache alpine-sdk && \
    adduser -D builder && addgroup builder abuild
COPY --chown=builder:builder packages/libdovi/ /home/builder/aports/libdovi/
WORKDIR /home/builder
RUN su builder -c 'abuild-keygen -an' && \
    cp .config/abuild/*.pub /etc/apk/keys/ && \
    su builder -c 'cd aports/libdovi && abuild -r -P /home/builder/packages' && \
    rm .config/abuild/*.rsa && \
    mkdir media-apks && \
    cp .config/abuild/*.pub packages/aports/"$(apk --print-arch)"/libdovi-[0-9]*.apk media-apks/

FROM os-base AS base
ENV SEANIME_SERVER_HOST=0.0.0.0
ENV SEANIME_SERVER_PORT=43211

COPY --from=go-builder --link --chown=1000:1000 /tmp/build/seanime /app/
COPY --link --chown=1000:1000 --chmod=755 scripts/healthcheck.sh /usr/local/bin/healthcheck.sh

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD ["healthcheck.sh"]

EXPOSE 43211
VOLUME ["/home/seanime/.config/Seanime"]

USER 1000
CMD ["/app/seanime"]

FROM base AS slim
USER root
# Use Alpine's libdovi once it includes the anyhow fix.
RUN --mount=from=media-package-builder,source=/home/builder/media-apks,target=/media-apks \
    key="$(basename /media-apks/*.pub)" && \
    cp "/media-apks/$key" /etc/apk/keys/ && \
    apk add --no-cache /media-apks/*.apk jellyfin-ffmpeg && \
    rm "/etc/apk/keys/$key" && \
    ln -s /usr/lib/jellyfin-ffmpeg/ffmpeg /usr/bin/ffmpeg && \
    ln -s /usr/lib/jellyfin-ffmpeg/ffprobe /usr/bin/ffprobe

USER 1000

FROM slim AS hwaccel
ARG TARGETARCH

USER root
RUN PACKAGES="mesa-va-gallium opencl-icd-loader libva-utils" && \
    if [ "$TARGETARCH" = "amd64" ]; then \
    PACKAGES="$PACKAGES libva-intel-driver intel-media-driver libvpl intel-compute-runtime onevpl-intel-gpu"; \
    fi && \
    apk add --no-cache $PACKAGES

RUN addgroup seanime video || true && \
    addgroup seanime render || true

USER 1000

FROM nvidia/cuda:13.5.0-base-ubuntu26.04 AS cuda
ENV NVIDIA_DRIVER_CAPABILITIES=all
ENV NVIDIA_VISIBLE_DEVICES=all
ENV SEANIME_SERVER_HOST=0.0.0.0
ENV SEANIME_SERVER_PORT=43211

# Temporarily remove Ubuntu's unused Pebble service manager.
# Drop this workaround once the NVIDIA base ships a fixed binary or omits it.
RUN rm -f /usr/bin/pebble && \
    apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates wget gnupg && \
    mkdir -p /etc/apt/keyrings && \
    wget -qO - https://repo.jellyfin.org/jellyfin_team.gpg.key | gpg --dearmor -o /etc/apt/keyrings/jellyfin.gpg && \
    . /etc/os-release && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/jellyfin.gpg] https://repo.jellyfin.org/ubuntu ${UBUNTU_CODENAME} main" > /etc/apt/sources.list.d/jellyfin.list && \
    apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends jellyfin-ffmpeg7 && \
    ln -s /usr/lib/jellyfin-ffmpeg/ffmpeg /usr/bin/ffmpeg && \
    ln -s /usr/lib/jellyfin-ffmpeg/ffprobe /usr/bin/ffprobe && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

RUN userdel -r ubuntu 2>/dev/null || true && \
    groupdel ubuntu 2>/dev/null || true && \
    groupadd -g 1000 seanime && \
    groupadd -r render 2>/dev/null || true && \
    useradd -u 1000 -g seanime -G video,render -m -d /home/seanime -s /bin/false seanime && \
    mkdir -p /home/seanime/.config/Seanime && \
    chown -R seanime:seanime /home/seanime

WORKDIR /app
COPY --from=go-builder --link --chown=1000:1000 /tmp/build/seanime /app/
COPY --link --chown=1000:1000 --chmod=755 scripts/healthcheck.sh /usr/local/bin/healthcheck.sh

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD ["healthcheck.sh"]

EXPOSE 43211
VOLUME ["/home/seanime/.config/Seanime"]

USER 1000
CMD ["/app/seanime"]
