FROM alpine:3.22

ARG TARGETARCH

# All privileged installation happens during image build, not at runtime.
RUN apk add --no-cache \
      bash ca-certificates curl nginx python3 tini unzip \
    && case "$TARGETARCH" in \
         amd64) XRAY_ARCH="64"; CF_ARCH="amd64" ;; \
         arm64) XRAY_ARCH="arm64-v8a"; CF_ARCH="arm64" ;; \
         *) echo "Unsupported architecture: $TARGETARCH"; exit 1 ;; \
       esac \
    && mkdir -p /tmp/download \
    && curl -fL --retry 3 \
       "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip" \
       -o /tmp/download/xray.zip \
    && unzip -q /tmp/download/xray.zip xray -d /usr/local/bin \
    && chmod 0755 /usr/local/bin/xray \
    && curl -fL --retry 3 \
       "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
       -o /usr/local/bin/cloudflared \
    && chmod 0755 /usr/local/bin/cloudflared \
    && rm -rf /tmp/download \
    && addgroup -S -g 101 app \
    && adduser -S -D -H -u 100 -G app app \
    && mkdir -p /app /tmp/hostless-argo \
    && chown -R app:app /tmp/hostless-argo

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
