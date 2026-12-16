# syntax=docker/dockerfile:1
#
# Xray-core (VLESS + WebSocket) on Render as a Docker web service.
#
# Two stages: the first pulls the official Xray release binary from GitHub and
# checks its SHA-256; the second is a small Alpine runtime with python3 (used
# for config rendering and for the HTTP front door that serves /health).
#
# The official image ghcr.io/xtls/xray-core is deliberately NOT used as the
# runtime base: it ships without a shell, so an entrypoint that renders a config
# at boot cannot run in it. We use the same official release artifact instead.
#
# Pinned release: v26.11.9 (published 2026-11-09).
# Bumping XRAY_VERSION means bumping XRAY_SHA256 with the digest GitHub lists
# for the new Xray-linux-64.zip asset.

FROM alpine:3.22 AS fetch

ARG XRAY_VERSION=v26.11.9
ARG XRAY_SHA256=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82

RUN apk add --no-cache curl unzip ca-certificates \
 && curl -fsSL --retry 3 --retry-delay 2 \
      -o /tmp/xray.zip \
      "https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-linux-64.zip" \
 && echo "${XRAY_SHA256}  /tmp/xray.zip" | sha256sum -c - \
 && unzip -q /tmp/xray.zip xray -d /out \
 && chmod 0755 /out/xray \
 && /out/xray version


FROM alpine:3.22 AS runtime

RUN apk add --no-cache python3 tini ca-certificates \
 && adduser -D -u 10001 -h /app app

WORKDIR /app

COPY --from=fetch /out/xray /usr/local/bin/xray
COPY config.template.json gateway.py entrypoint.sh ./

RUN chmod 0755 entrypoint.sh gateway.py /usr/local/bin/xray

# PORT is injected by Render at runtime; these are the defaults for local runs.
ENV PORT=10000 \
    WS_PATH=/ws \
    XRAY_PORT=18011 \
    XRAY_BIN=/usr/local/bin/xray \
    XRAY_CONFIG=/tmp/xray-config.json \
    FRONT_PROXY=on \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

USER 10001

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD python3 -c "import os,sys,urllib.request as u; \
    r=u.urlopen('http://127.0.0.1:%s/health'%os.environ.get('PORT','10000'),timeout=4); \
    sys.exit(0 if r.status==200 else 1)"

ENTRYPOINT ["/sbin/tini", "--", "/app/entrypoint.sh"]
