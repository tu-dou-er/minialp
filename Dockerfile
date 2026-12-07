
FROM alpine:3.22

# 1. 安装运行依赖
RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    nginx \
    python3 \
    tini \
    unzip

# 2. 自动识别 CPU 架构
RUN set -eux; \
    ARCH="$(apk --print-arch)"; \
    case "$ARCH" in \
      x86_64) \
        XRAY_ARCH="64"; \
        CF_ARCH="amd64" \
        ;; \
      aarch64) \
        XRAY_ARCH="arm64-v8a"; \
        CF_ARCH="arm64" \
        ;; \
      *) \
        echo "Unsupported architecture: $ARCH"; \
        exit 1 \
        ;; \
    esac; \
    echo "$XRAY_ARCH" > /tmp/xray_arch; \
    echo "$CF_ARCH" > /tmp/cf_arch

# 3. 下载 Xray
RUN set -eux; \
    XRAY_ARCH="$(cat /tmp/xray_arch)"; \
    curl -fL --retry 3 \
      "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip" \
      -o /tmp/xray.zip; \
    unzip -q /tmp/xray.zip xray -d /usr/local/bin; \
    chmod 0755 /usr/local/bin/xray; \
    rm -f /tmp/xray.zip

# 4. 下载 Cloudflared
RUN set -eux; \
    CF_ARCH="$(cat /tmp/cf_arch)"; \
    curl -fL --retry 3 \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
      -o /usr/local/bin/cloudflared; \
    chmod 0755 /usr/local/bin/cloudflared; \
    /usr/local/bin/cloudflared --version

# 5. 创建非 root 用户和运行目录
RUN set -eux; \
    addgroup -S app; \
    adduser -S -D -H -G app app; \
    mkdir -p /app /tmp/hostless-argo; \
    chown -R app:app /tmp/hostless-argo; \
    rm -f /tmp/xray_arch /tmp/cf_arch

WORKDIR /app

COPY --chmod=0555 start.sh /app/start.sh
COPY --chmod=0444 app.py /app/app.py

ENV PORT=8000
ENV XRAY_PORT=10000
ENV WS_PATH=/ws

EXPOSE 8000

USER app

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["/bin/bash", "/app/start.sh"]
