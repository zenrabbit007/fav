#!/bin/bash
# Installs smbsearch as a systemd *system* service.
#
#   git clone https://github.com/zenrabbit007/fav.git ~/fav
#   sudo ~/fav/server/install.sh            # install or upgrade
#   sudo ~/fav/server/install.sh --purge    # remove everything, index included
#
# Re-running after `git pull` is the upgrade path: it replaces the script, keeps
# the certificate (and therefore the pinned fingerprint) and the token, and
# restarts the unit.
set -euo pipefail

NAME=smbsearch
PREFIX=/opt/$NAME
CONF=/etc/$NAME
STATE=/var/lib/$NAME
UNIT=/etc/systemd/system/$NAME.service
SETTINGS=$CONF/install.conf

die() { echo "install: $*" >&2; exit 1; }
say() { echo "==> $*"; }
note() { echo "    $*"; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ -f "$SRC/smbsearch.py" ] || die "smbsearch.py not found in $SRC"
[ -f "$SRC/smbsearch.service" ] || die "smbsearch.service not found in $SRC"

# Defaults; flags override, and install.conf makes a bare re-run keep them.
ROOT_DIR=/mnt/data
PORT=8737
BIND=0.0.0.0
MAC_ROOT=
RUN_USER=${SUDO_USER:-}
SAN=""
TOKEN=""
TOKEN_GIVEN=0
TLS=1
NEW_TOKEN=0
UNINSTALL=0
PURGE=0
if [ -f "$SETTINGS" ]; then
  # shellcheck disable=SC1090
  . "$SETTINGS"
fi

usage() {
  cat <<EOF
usage: sudo $0 [options]

  --root PATH          directory tree to index (default $ROOT_DIR)
  --port N             listen port (default $PORT)
  --host ADDR          bind address (default $BIND)
  --map SERVER:CLIENT  rewrite result paths in /search replies, e.g.
                       /mnt/data:/Volumes/data; off by default, because the
                       mount point is a property of each client
  --user NAME          run as this user (default: whoever ran sudo)
  --san LIST           extra subjectAltName entries for a new certificate,
                       comma separated, e.g. DNS:fileserver,IP:192.168.1.10
  --token VALUE        use this shared token instead of generating one
  --new-token          generate a new token even if one exists
  --tls                serve HTTPS (default)
  --no-tls             serve plain HTTP (not recommended)
  --uninstall          stop the service and remove its files
  --purge              with --uninstall, delete the index too
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT_DIR="${2:?--root needs a path}"; shift 2 ;;
    --port) PORT="${2:?--port needs a number}"; shift 2 ;;
    --host) BIND="${2:?--host needs an address}"; shift 2 ;;
    --map) MAC_ROOT="${2-}"; shift 2 ;;
    --user) RUN_USER="${2:?--user needs a name}"; shift 2 ;;
    --san) SAN="${2:?--san needs a value}"; shift 2 ;;
    --token) TOKEN="${2:?--token needs a value}"; TOKEN_GIVEN=1; shift 2 ;;
    --new-token) NEW_TOKEN=1; shift ;;
    --no-tls) TLS=0; shift ;;
    --tls) TLS=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) UNINSTALL=1; PURGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option $1 (try --help)" ;;
  esac
done

# --map takes SERVER:CLIENT but the unit only needs the client half after the
# root: install.conf keeps whatever was given, so normalise both to CLIENT.
case "$MAC_ROOT" in
  "$ROOT_DIR":*) MAC_ROOT="${MAC_ROOT#"$ROOT_DIR":}" ;;
esac

stop_legacy_user_service() {
  [ -n "$RUN_USER" ] || return 0
  local legacy="/home/$RUN_USER/.config/systemd/user/$NAME.service"
  if [ -f "$legacy" ]; then
    say "stopping the old user service"
    systemctl --user --machine="$RUN_USER@.host" disable --now "$NAME" >/dev/null 2>&1 || true
    mv "$legacy" "$legacy.disabled"
    note "moved $legacy aside (.disabled); the old tree at /home/$RUN_USER/$NAME can be deleted"
  fi
}

if [ "$UNINSTALL" -eq 1 ]; then
  say "removing $NAME"
  systemctl disable --now "$NAME" >/dev/null 2>&1 || true
  rm -f "$UNIT"
  systemctl daemon-reload
  rm -rf "$PREFIX" "$CONF"
  rm -f "$ROOT_DIR/.fav/server.json"
  rmdir "$ROOT_DIR/.fav" 2>/dev/null || true
  if [ "$PURGE" -eq 1 ]; then
    rm -rf "$STATE"
    note "index deleted"
  else
    note "kept $STATE (--purge deletes the index too)"
  fi
  echo "done"
  exit 0
fi

# ---------------------------------------------------------------- preflight

[ -d "$ROOT_DIR" ] || die "root directory does not exist: $ROOT_DIR"
[ -n "$RUN_USER" ] || die "no --user given and sudo was not used; pass --user NAME"
id -u "$RUN_USER" >/dev/null 2>&1 || die "user does not exist: $RUN_USER"
RUN_GROUP=$(id -gn "$RUN_USER")
command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import sqlite3, ssl, fcntl' 2>/dev/null || die "python3 lacks sqlite3/ssl modules"
if [ "$TLS" -eq 1 ] && ! command -v openssl >/dev/null; then
  die "openssl is required for TLS (or pass --no-tls)"
fi

# ------------------------------------------------------------------- files

say "installing to $PREFIX"
install -d -m 755 "$PREFIX"
install -m 755 "$SRC/smbsearch.py" "$PREFIX/smbsearch.py"

install -d -m 755 "$CONF"
install -d -m 750 -o "$RUN_USER" -g "$RUN_GROUP" "$STATE"
install -d -m 750 -o root -g "$RUN_GROUP" "$CONF/tls"

LEGACY="/home/$RUN_USER/$NAME"

# Migrating from the old user service: keep its certificate (clients pin the
# fingerprint), its token and its index, so nothing changes for the clients.
if [ "$TLS" -eq 1 ] && [ ! -f "$CONF/tls/fav-nas.crt" ] && [ -f "$LEGACY/fav-nas.crt" ]; then
  say "importing the existing certificate"
  install -m 644 "$LEGACY/fav-nas.crt" "$CONF/tls/fav-nas.crt"
  if [ -f "$LEGACY/fav-nas.key" ]; then
    install -m 640 -g "$RUN_GROUP" "$LEGACY/fav-nas.key" "$CONF/tls/fav-nas.key"
  fi
fi

if [ "$TOKEN_GIVEN" -eq 0 ] && [ "$NEW_TOKEN" -eq 0 ] && [ -f "$CONF/env" ]; then
  TOKEN=$(sed -n 's/^SMBSEARCH_TOKEN=//p' "$CONF/env" | head -n1)
fi
if [ "$TOKEN_GIVEN" -eq 0 ] && [ -z "$TOKEN" ] && [ "$NEW_TOKEN" -eq 0 ] && [ -f "$LEGACY/env" ]; then
  TOKEN=$(sed -n 's/^SMBSEARCH_TOKEN=//p' "$LEGACY/env" | head -n1)
  [ -n "$TOKEN" ] && say "importing the existing token"
fi
if [ -z "$TOKEN" ]; then
  TOKEN=$(openssl rand -base64 32 2>/dev/null || python3 -c 'import base64,os;print(base64.b64encode(os.urandom(32)).decode())')
  say "generated a new token"
fi

if [ "$TLS" -eq 1 ] && [ ! -f "$CONF/tls/fav-nas.crt" ]; then
  say "generating a self-signed certificate"
  SHORT=$(hostname -s 2>/dev/null || hostname)
  FQDN=$(hostname -f 2>/dev/null || hostname)
  ALT="DNS:$SHORT,DNS:$FQDN"
  IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  if [ -n "$IP" ]; then
    ALT="$ALT,IP:$IP"
  fi
  ALT="$ALT,IP:127.0.0.1"
  if [ -n "$SAN" ]; then
    ALT="$ALT,$SAN"
  fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
    -keyout "$CONF/tls/fav-nas.key" -out "$CONF/tls/fav-nas.crt" \
    -subj "/CN=$NAME" -addext "subjectAltName=$ALT" >/dev/null 2>&1 \
    || die "openssl could not create the certificate"
  chmod 644 "$CONF/tls/fav-nas.crt"
  chmod 640 "$CONF/tls/fav-nas.key"
  chgrp "$RUN_GROUP" "$CONF/tls/fav-nas.key"
fi

# The fingerprint goes next to the token so a client can be set up from this
# file alone, without digging through the journal.
PIN=""
if [ "$TLS" -eq 1 ]; then
  PIN=$(openssl x509 -in "$CONF/tls/fav-nas.crt" -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1)
fi

umask 077
{
  printf 'SMBSEARCH_TOKEN=%s\n' "$TOKEN"
  if [ -n "$PIN" ]; then
    printf 'SMBSEARCH_CERT_SHA256=%s\n' "$PIN"
  fi
} > "$CONF/env"
chown root:root "$CONF/env"
chmod 600 "$CONF/env"
umask 022

if [ ! -f "$STATE/index.db" ] && [ -f "$LEGACY/index.db" ]; then
  say "copying the existing index (saves a rebuild)"
  cp -f "$LEGACY/index.db" "$STATE/index.db"
  for suffix in -wal -shm; do
    if [ -f "$LEGACY/index.db$suffix" ]; then
      cp -f "$LEGACY/index.db$suffix" "$STATE/index.db$suffix"
    fi
  done
  chown -R "$RUN_USER:$RUN_GROUP" "$STATE"
  note "copied $(du -h "$STATE/index.db" | cut -f1)"
fi

# -------------------------------------------------------------------- unit

say "writing $UNIT"
PROTECT_HOME=yes
case "$ROOT_DIR" in
  /home/*|/root/*) PROTECT_HOME=read-only ;;
esac

MAP_ARG=""
if [ -n "$MAC_ROOT" ]; then
  MAP_ARG="$ROOT_DIR:$MAC_ROOT"
fi

sed -e "s|@USER@|$RUN_USER|g" \
    -e "s|@GROUP@|$RUN_GROUP|g" \
    -e "s|@ROOT@|$ROOT_DIR|g" \
    -e "s|@PORT@|$PORT|g" \
    -e "s|@BIND@|$BIND|g" \
    -e "s|@MAP@|$MAP_ARG|g" \
    -e "s|@PROTECT_HOME@|$PROTECT_HOME|g" \
    "$SRC/smbsearch.service" > "$UNIT.tmp"
if [ -z "$MAP_ARG" ]; then
  sed -i '/--map /d' "$UNIT.tmp"
fi
if [ "$TLS" -eq 0 ]; then
  sed -i '/--tls-cert/d; /--tls-key/d' "$UNIT.tmp"
fi
mv "$UNIT.tmp" "$UNIT"
chmod 644 "$UNIT"

cat > "$SETTINGS" <<EOF
ROOT_DIR=$ROOT_DIR
PORT=$PORT
BIND=$BIND
MAC_ROOT=$MAC_ROOT
RUN_USER=$RUN_USER
SAN=$SAN
TLS=$TLS
EOF
chmod 600 "$SETTINGS"

# ------------------------------------------------------------------- start

stop_legacy_user_service

say "starting $NAME"
systemctl daemon-reload
systemctl enable "$NAME" >/dev/null 2>&1
systemctl restart "$NAME"

SCHEME=https
[ "$TLS" -eq 0 ] && SCHEME=http

HEALTH=""
for _ in $(seq 1 30); do
  if HEALTH=$(curl --fail --silent --max-time 3 --insecure \
      -H "X-Token: $TOKEN" "$SCHEME://127.0.0.1:$PORT/health" 2>/dev/null); then
    break
  fi
  HEALTH=""
  sleep 1
done

echo
if [ -z "$HEALTH" ]; then
  echo "install: the service did not answer on $SCHEME://127.0.0.1:$PORT/"
  echo "         journalctl -u $NAME -n 40 --no-pager"
  exit 1
fi

# Publish the same parameters where a Mac that mounts the share can find them,
# so the client's "Detect from share" needs nothing typed by hand. Written as
# root and read-only for the share's users: the server keeps using /etc/smbsearch/env.
SHARE_CONF="$ROOT_DIR/.fav"
install -d -m 755 "$SHARE_CONF"
SE_TOKEN="$TOKEN" SE_PIN="$PIN" SE_PORT="$PORT" SE_TLS="$TLS" \
SE_ROOT="$ROOT_DIR" SE_MACROOT="$MAC_ROOT" python3 - "$SHARE_CONF/server.json" <<'PY'
import json, os, sys, time

env = os.environ
doc = {
    "version": 1,
    "port": int(env["SE_PORT"]),
    "tls": env["SE_TLS"] == "1",
    "token": env["SE_TOKEN"],
    "root": env["SE_ROOT"],
    "mac_root": env["SE_MACROOT"],
    "updated": int(time.time()),
}
if doc["tls"] and env.get("SE_PIN"):
    doc["pin"] = env["SE_PIN"]
with open(sys.argv[1], "w") as fh:
    json.dump(doc, fh, indent=1, sort_keys=True)
    fh.write("\n")
PY
chown -R root:root "$SHARE_CONF"
chmod 644 "$SHARE_CONF/server.json"
chmod 555 "$SHARE_CONF"
note "published $SHARE_CONF/server.json for client detection"

ENTRIES=$(printf '%s' "$HEALTH" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("entries", "?"))')
echo "  service  systemctl status $NAME"
echo "  index    $ENTRIES entries in $STATE/index.db"
echo "  url      $SCHEME://$(hostname -s 2>/dev/null || hostname):$PORT/"
if [ "$TLS" -eq 1 ]; then
  echo "  pin      $PIN"
fi
echo "  token    $TOKEN"
echo
echo "  both are in $CONF/env (0600) for later: SMBSEARCH_TOKEN, SMBSEARCH_CERT_SHA256"
echo "  detect   mount the share and press Detect from share in Fav ($ROOT_DIR/.fav/server.json)"
echo
echo "  Fav: Settings -> Server -> host, port, Use TLS, certificate SHA-256, token."
echo "  Upgrade: cd <checkout> && git pull && sudo $0"
