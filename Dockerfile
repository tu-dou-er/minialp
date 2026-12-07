# Minimal Alpine Linux userspace for Hostless-style container deployments.
# This is a container, not a full VM/VPS.
FROM alpine:3.22

ENV TZ=UTC \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apk add --no-cache \
      bash \
      ca-certificates \
      curl \
      git \
      python3 \
      py3-pip \
      tini \
      tzdata \
    && addgroup -S app \
    && adduser -S -D -H -G app app \
    && mkdir -p /app /data \
    && chown -R app:app /app /data

WORKDIR /app
COPY --chown=app:app server.py /app/server.py
COPY --chown=app:app start.sh /app/start.sh
RUN chmod 755 /app/start.sh

USER app
EXPOSE 8080

# Lightweight HTTP health endpoint. Host platform should probe GET /health.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2)" || exit 1

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["/app/start.sh"]
