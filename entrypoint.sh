#!/bin/sh
# entrypoint.sh - renders config.json from config.template.json and starts the service.
#
# Environment:
#   XRAY_UUID    required. VLESS user id, a 8-4-4-4-12 hex UUID.
#   PORT         public port Render exposes (default 10000).
#   WS_PATH      WebSocket path (default /ws). XRAY_WS_PATH and a bare PATH that
#                looks like a URL path are accepted as aliases.
#   XRAY_PORT    internal port of the Xray inbound (default 18011).
#   FRONT_PROXY  on  -> python front door on PORT, Xray on 127.0.0.1:XRAY_PORT
#                off -> Xray binds 0.0.0.0:PORT itself, no /health
#   XRAY_DRY_RUN 1 -> render the config, print it masked, exit 0 (no server)
set -eu

# ---------------------------------------------------------------------------
# 1. A WebSocket path may have been put in the PATH variable by mistake. Read it
#    there if it looks like one, then repair the shell PATH before anything runs.
# ---------------------------------------------------------------------------
_ws_from_path=""
_orig_path="${PATH:-}"
case "$_orig_path" in
  /*) case "$_orig_path" in *:*) : ;; *) _ws_from_path="$_orig_path"; _orig_path="" ;; esac ;;
esac
if [ -n "$_orig_path" ]; then
  export PATH="$_orig_path"
else
  export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
fi

log() { printf '%s entrypoint: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { printf '%s entrypoint: FATAL: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; exit 1; }

# Python renders the config. PYTHON can be set explicitly; otherwise look in the
# usual places, then on PATH.
PYTHON="${PYTHON:-}"
if [ -z "$PYTHON" ]; then
  for _cand in /usr/bin/python3 /usr/local/bin/python3 /bin/python3; do
    if [ -x "$_cand" ]; then PYTHON="$_cand"; break; fi
  done
fi
[ -n "$PYTHON" ] || PYTHON=$(command -v python3 2>/dev/null || true)
[ -n "$PYTHON" ] || die "python3 not found (set PYTHON=/path/to/python3)"
export PYTHON

APP_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TEMPLATE="${TEMPLATE:-$APP_DIR/config.template.json}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
XRAY_CONFIG="${XRAY_CONFIG:-/tmp/xray-config.json}"
FRONT_PROXY="${FRONT_PROXY:-on}"
XRAY_DRY_RUN="${XRAY_DRY_RUN:-0}"

[ -r "$TEMPLATE" ] || die "template not found: $TEMPLATE"

# ---------------------------------------------------------------------------
# 2. Validate the UUID (no placeholder ever reaches a running service)
# ---------------------------------------------------------------------------
XRAY_UUID="${XRAY_UUID:-}"
[ -n "$XRAY_UUID" ] || die "XRAY_UUID is required. Generate one: python3 -c 'import uuid;print(uuid.uuid4())'"

printf '%s' "$XRAY_UUID" \
  | grep -Eqx '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' \
  || die "XRAY_UUID is not a valid UUID (expected 8-4-4-4-12 hex, e.g. 3f1b2c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d)"

case "$XRAY_UUID" in
  00000000-0000-4000-8000-000000000000|00000000-0000-0000-0000-000000000000|11111111-1111-1111-1111-111111111111)
    die "XRAY_UUID is still the placeholder value. Set a real UUID in the environment." ;;
esac

# ---------------------------------------------------------------------------
# 3. Ports and path
# ---------------------------------------------------------------------------
PORT="${PORT:-10000}"
XRAY_PORT="${XRAY_PORT:-18011}"
is_port() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

is_port "$PORT" || die "PORT is not a valid port number: '$PORT'"
is_port "$XRAY_PORT" || die "XRAY_PORT is not a valid port number: '$XRAY_PORT'"

WS_PATH="${XRAY_WS_PATH:-${_ws_from_path:-${WS_PATH:-/ws}}}"
case "$WS_PATH" in /*) : ;; *) WS_PATH="/$WS_PATH" ;; esac
WS_PATH="${WS_PATH%/}"
[ -n "$WS_PATH" ] || WS_PATH="/ws"
case "$WS_PATH" in
  *[[:space:]]*|*'"'*|*"'"*|*'\'*|*'?'*|*'#'*|*'<'*|*'>'*|*'&'*)
    die "WS_PATH contains characters that are not allowed: '$WS_PATH'" ;;
esac

case "$FRONT_PROXY" in
  on|ON|1|true|yes|off|OFF|0|false|no) : ;;
  *) die "FRONT_PROXY must be on or off, got '$FRONT_PROXY'" ;;
esac
case "$FRONT_PROXY" in on|ON|1|true|yes) FRONT_PROXY=on ;; *) FRONT_PROXY=off ;; esac

if [ "$FRONT_PROXY" = "on" ]; then
  XRAY_LISTEN="${XRAY_LISTEN:-127.0.0.1}"
  if [ "$PORT" = "$XRAY_PORT" ]; then
    die "PORT and XRAY_PORT are both $PORT; the front door needs its own port"
  fi
else
  XRAY_LISTEN="${XRAY_LISTEN:-0.0.0.0}"
  XRAY_PORT="$PORT"   # direct mode: the inbound answers on the public port itself
fi

export XRAY_UUID PORT WS_PATH XRAY_PORT XRAY_LISTEN FRONT_PROXY XRAY_BIN XRAY_CONFIG TEMPLATE

# ---------------------------------------------------------------------------
# 4. Render config.json from the template (python keeps it honest: JSON only)
# ---------------------------------------------------------------------------
log "template=$TEMPLATE out=$XRAY_CONFIG front_proxy=$FRONT_PROXY"
"$PYTHON" - <<'PY' || die "config rendering failed"
import json, os, re, sys

template_path = os.environ["TEMPLATE"]
out_path = os.environ["XRAY_CONFIG"]
uuid = os.environ["XRAY_UUID"]
ws_path = os.environ["WS_PATH"]
xray_port = int(os.environ["XRAY_PORT"])
listen = os.environ["XRAY_LISTEN"]
public_port = int(os.environ["PORT"])

raw = open(template_path, "r", encoding="utf-8").read()
tokens = {
    "${XRAY_UUID}": uuid,
    "${WS_PATH}": ws_path,
    "${XRAY_PORT}": str(xray_port),
    "${XRAY_LISTEN}": listen,
}
for key, value in tokens.items():
    raw = raw.replace(key, value)

leftover = re.findall(r"\$\{[A-Z_]+\}", raw)
if leftover:
    sys.exit("unsubstituted tokens in template: " + ", ".join(sorted(set(leftover))))

try:
    cfg = json.loads(raw)
except json.JSONDecodeError as exc:
    sys.exit(f"rendered config is not valid JSON: {exc}")

# The port and every other structural field are typed here, not in the template,
# so a bad value fails here instead of inside xray.
inbound = cfg["inbounds"][0]
inbound["port"] = int(inbound["port"])
inbound["listen"] = listen
inbound["streamSettings"]["wsSettings"]["path"] = ws_path

assert inbound["protocol"] == "vless", inbound["protocol"]
assert len(inbound["settings"]["clients"]) == 1 and inbound["settings"]["clients"][0]["id"] == uuid
assert inbound["streamSettings"]["network"] == "ws"
assert inbound["streamSettings"]["security"] == "none"
assert cfg["outbounds"][0]["protocol"] == "freedom"
assert any(o.get("protocol") == "blackhole" for o in cfg["outbounds"]), "block outbound missing"
assert cfg["routing"]["rules"][0]["outboundTag"] == "block"
assert "api" not in cfg and "stats" not in cfg and "policy" not in cfg, "stats/api must stay off"
assert cfg["log"]["access"] == "none" and cfg["log"]["loglevel"] == "warning"

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
os.chmod(out_path, 0o600)

masked = json.loads(json.dumps(cfg))
masked["inbounds"][0]["settings"]["clients"][0]["id"] = "********-****-****-****-" + uuid[-4:]
print("entrypoint: generated config (masked):")
print(json.dumps(masked, indent=2, ensure_ascii=False))
print(f"entrypoint: public_port={public_port} xray_listen={listen}:{xray_port} ws_path={ws_path}")
PY

# ---------------------------------------------------------------------------
# 5. Let Xray check its own config when the real binary is present
# ---------------------------------------------------------------------------
if [ "$XRAY_DRY_RUN" = "1" ]; then
  log "dry run: config written to $XRAY_CONFIG, not starting anything"
  exit 0
fi

if [ -x "$XRAY_BIN" ]; then
  if out=$("$XRAY_BIN" run -test -c "$XRAY_CONFIG" 2>&1); then
    log "xray config test: ok"
  else
    printf '%s\n' "$out" >&2
    die "xray rejected the generated config"
  fi
else
  die "xray binary not executable: $XRAY_BIN"
fi

# ---------------------------------------------------------------------------
# 6. Start
# ---------------------------------------------------------------------------
if [ "$FRONT_PROXY" = "off" ]; then
  log "front proxy off: xray binds ${XRAY_LISTEN}:${PORT} directly, /health is not served"
  exec "$XRAY_BIN" run -c "$XRAY_CONFIG"
fi

log "starting front door on 0.0.0.0:${PORT}"
exec "$PYTHON" "$APP_DIR/gateway.py"
