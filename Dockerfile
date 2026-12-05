FROM --platform=$BUILDPLATFORM alpine:latest AS assets

ARG TARGETARCH
ARG TARGETVARIANT
ARG MIHOMO_VERSION=latest
ARG METACUBEXD_REF=refs/heads/gh-pages
ARG COUNTRY_MMDB_URL=https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb
ARG UPSTREAM_CACHE_BUST=manual
ARG UPX_COMPRESS=true

RUN set -eux; \
    apk add --no-cache ca-certificates-bundle curl upx; \
    echo "Upstream cache bust: $UPSTREAM_CACHE_BUST"; \
    mkdir -p \
        /rootfs/etc/mihomo/ui \
        /rootfs/opt/mihomo \
        /rootfs/run/mihomo \
        /rootfs/usr/local/bin; \
    if [ "$MIHOMO_VERSION" = "latest" ]; then \
        MIHOMO_VERSION="$(curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest | grep 'tag_name' | cut -d'"' -f4)"; \
    fi; \
    case "${TARGETARCH}${TARGETVARIANT}" in \
        amd64) MIHOMO_ASSET="mihomo-linux-amd64-${MIHOMO_VERSION}.gz" ;; \
        arm64) MIHOMO_ASSET="mihomo-linux-arm64-${MIHOMO_VERSION}.gz" ;; \
        armv7) MIHOMO_ASSET="mihomo-linux-armv7-${MIHOMO_VERSION}.gz" ;; \
        *) echo "Unsupported target: ${TARGETARCH}/${TARGETVARIANT}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/${MIHOMO_ASSET}" -o /tmp/mihomo.gz; \
    gunzip /tmp/mihomo.gz; \
    install -m 0755 /tmp/mihomo /rootfs/usr/local/bin/clash; \
    if [ "$UPX_COMPRESS" = "true" ]; then \
        upx --best --lzma /rootfs/usr/local/bin/clash; \
    fi; \
    curl -fsSL "https://github.com/MetaCubeX/metacubexd/archive/${METACUBEXD_REF}.zip" -o /tmp/ui.zip; \
    unzip -q /tmp/ui.zip -d /tmp/ui; \
    mv "$(find /tmp/ui -mindepth 1 -maxdepth 1 -type d | head -n 1)" /rootfs/etc/mihomo/ui/xd; \
    find /rootfs/etc/mihomo/ui/xd -type f -name '*.map' -delete; \
    printf '%s\n' "$METACUBEXD_REF" > /rootfs/etc/mihomo/ui/xd/.metacubexd-ref; \
    curl -fsSL "$COUNTRY_MMDB_URL" -o /rootfs/etc/mihomo/country.mmdb; \
    ln -sf country.mmdb /rootfs/etc/mihomo/Country.mmdb; \
    rm -rf /tmp/mihomo /tmp/ui /tmp/ui.zip

COPY clash/ /rootfs/etc/mihomo/

FROM alpine:latest AS rootfs

ARG RUNTIME_TZ=Asia/Shanghai

COPY entrypoint.cpp /src/entrypoint.cpp

RUN set -eux; \
    apk add --no-cache \
        busybox-static \
        ca-certificates-bundle \
        g++ \
        tzdata; \
    mkdir -p \
        /out/bin \
        /out/dev \
        /out/etc/ssl/certs \
        /out/opt/mihomo \
        /out/proc \
        /out/root \
        /out/run/mihomo \
        /out/sys \
        /out/tmp \
        "/out/usr/share/zoneinfo/$(dirname "$RUNTIME_TZ")"; \
    chmod 1777 /out/tmp; \
    g++ -std=c++17 -Os -s -static -fno-exceptions -fno-rtti -Wall -Wextra -Werror \
        /src/entrypoint.cpp -o /out/opt/mihomo/entrypoint; \
    install -m 0755 /bin/busybox.static /out/bin/busybox; \
    for applet in sh ash ls cat ps ip ping grep vi rm cp mv mkdir ln chmod kill env \
                  head tail find df du free netstat wget awk sed tr cut wc sleep date \
                  uname hostname id whoami mount umount sysctl touch echo printf test '['; do \
        ln -sf busybox "/out/bin/$applet"; \
    done; \
    cp /etc/ssl/certs/ca-certificates.crt /out/etc/ssl/certs/ca-certificates.crt; \
    cp "/usr/share/zoneinfo/$RUNTIME_TZ" "/out/usr/share/zoneinfo/$RUNTIME_TZ"; \
    ln -sf "/usr/share/zoneinfo/$RUNTIME_TZ" /out/etc/localtime; \
    printf 'root:x:0:0:root:/root:/bin/sh\n' > /out/etc/passwd; \
    printf 'root:x:0:\n' > /out/etc/group

COPY --from=assets /rootfs/ /out/

FROM scratch

ARG RUNTIME_TZ=Asia/Shanghai

COPY --from=rootfs /out/ /

ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    CLASH_CONFIG="/etc/mihomo" \
    CLASH_CONFIG_DIR="/etc/mihomo" \
    CLASH_RUNTIME_DIR="/run/mihomo" \
    CLASH_HOME="/run/mihomo" \
    TZ="${RUNTIME_TZ}"

ENTRYPOINT ["/opt/mihomo/entrypoint"]
