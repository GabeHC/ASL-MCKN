#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="2.3"
DEFAULT_NODE="60143"
STATS_URL="https://api.allstarlink.org/v1/stats/keyed"
STATE_BASE="/var/lib/asterisk/state"
ASTERISK_CLI="/usr/sbin/asterisk"
FLOCK="/usr/bin/flock"
CURL="/usr/bin/curl"

usage() {
  printf 'Usage: %s [LOCAL_NODE] [MODE]\n' "${0##*/}" >&2
  printf 'Modes: 0 reconnect, 1 disconnect, 2 monitor, 3 transceive, 4 local monitor\n' >&2
}

error() { printf 'mckn: %s\n' "$*" >&2; }

valid_node() {
  [[ "$1" =~ ^[1-9][0-9]{0,6}$ ]]
}

atomic_write() {
  local destination="$1" value="$2" temporary
  temporary="$(/usr/bin/mktemp "${destination}.tmp.XXXXXX")" || return 1
  if ! printf '%s\n' "$value" > "$temporary"; then
    /usr/bin/rm -f -- "$temporary"
    return 1
  fi
  /usr/bin/chmod 0640 "$temporary" || { /usr/bin/rm -f -- "$temporary"; return 1; }
  if ! /usr/bin/mv -f -- "$temporary" "$destination"; then
    /usr/bin/rm -f -- "$temporary"
    return 1
  fi
}

save_state() {
  local node="$1" mode="$2"
  atomic_write "$STATE_NODE" "$node" || { error 'could not safely save last node'; return 1; }
  atomic_write "$STATE_MODE" "$mode" || { error 'could not safely save last mode'; return 1; }
}

LOCAL_NODE="${1:-$DEFAULT_NODE}"
MODE_IN="${2:-2}"
if [[ $# -gt 2 ]]; then usage; exit 2; fi
if ! valid_node "$LOCAL_NODE"; then error 'local node must be a positive node number (1-7 digits)'; exit 2; fi
case "$MODE_IN" in 0|1|2|3|4) ;; *) error "invalid mode: $MODE_IN"; usage; exit 2 ;; esac
MODE="$MODE_IN"
[[ "$MODE" == 4 ]] && MODE=74

STATE_DIR="${STATE_BASE}/${LOCAL_NODE}"
STATE_NODE="${STATE_DIR}/last_connected_node.txt"
STATE_MODE="${STATE_DIR}/last_mode.txt"
LOCKFILE="${STATE_DIR}/asl-mckn.lock"

if [[ ! -x "$FLOCK" || ! -x "$ASTERISK_CLI" ]]; then error 'flock or the Asterisk CLI is unavailable'; exit 1; fi
umask 077
if ! /usr/bin/install -d -m 0750 "$STATE_DIR"; then error "cannot prepare state directory $STATE_DIR"; exit 1; fi
exec 9>"$LOCKFILE" || { error 'cannot open state lock'; exit 1; }
if ! "$FLOCK" -n 9; then error 'another MCKN request is already running'; exit 0; fi

LAST_NODE=''
LAST_MODE=2
if [[ -e "$STATE_NODE" ]]; then
  if [[ ! -f "$STATE_NODE" || -L "$STATE_NODE" || ! -r "$STATE_NODE" ]]; then error 'last-node state is not a readable regular file'; exit 1; fi
  IFS= read -r LAST_NODE < "$STATE_NODE" || [[ -n "$LAST_NODE" ]]
  if [[ -n "$LAST_NODE" ]] && ! valid_node "$LAST_NODE"; then error 'last-node state contains an invalid node number'; exit 1; fi
fi
if [[ -e "$STATE_MODE" ]]; then
  if [[ ! -f "$STATE_MODE" || -L "$STATE_MODE" || ! -r "$STATE_MODE" ]]; then error 'last-mode state is not a readable regular file'; exit 1; fi
  IFS= read -r LAST_MODE < "$STATE_MODE" || [[ -n "$LAST_MODE" ]]
  case "$LAST_MODE" in 2|3|74) ;; *) error 'last-mode state is invalid'; exit 1 ;; esac
fi

if [[ "$MODE" == 1 || "$MODE" == 0 ]]; then
  if [[ -z "$LAST_NODE" ]]; then error 'there is no saved node'; exit 1; fi
  if [[ "$MODE" == 1 ]]; then REQUEST_MODE=1; else REQUEST_MODE="$LAST_MODE"; fi
  if ! "$ASTERISK_CLI" -rx "rpt fun $LOCAL_NODE *${REQUEST_MODE}${LAST_NODE}"; then error 'Asterisk CLI request failed'; exit 1; fi
  exit 0
fi

if [[ ! -x "$CURL" ]] || ! command -v python3 >/dev/null 2>&1; then error 'curl and Python 3 are required for modes 2-4'; exit 1; fi
TMP_JSON="$(/usr/bin/mktemp)" || { error 'cannot create a temporary response file'; exit 1; }
TMP_LIST="$(/usr/bin/mktemp)" || { /usr/bin/rm -f -- "$TMP_JSON"; error 'cannot create a temporary candidate file'; exit 1; }
trap '/usr/bin/rm -f -- "$TMP_JSON" "$TMP_LIST"' EXIT
if ! "$CURL" --fail --silent --show-error --location --max-time 20 --proto '=https' --tlsv1.2 "$STATS_URL" -o "$TMP_JSON"; then
  error 'failed to retrieve AllStarLink keyed-node statistics over HTTPS'; exit 1
fi

if ! python3 - "$TMP_JSON" "$LAST_NODE" > "$TMP_LIST" <<'PYTHON'
import json
import re
import sys

path, excluded = sys.argv[1:]
node_pattern = re.compile(r"^[1-9][0-9]{0,6}$")
try:
    with open(path, "r", encoding="utf-8") as response:
        payload = json.load(response)
except (OSError, UnicodeError, json.JSONDecodeError) as exc:
    print(f"mckn: invalid statistics JSON: {exc}", file=sys.stderr)
    raise SystemExit(1)

nodes = payload.get("nodes") if isinstance(payload, dict) else None
if not isinstance(nodes, list):
    print("mckn: statistics response has no nodes array", file=sys.stderr)
    raise SystemExit(1)

candidates = {}
for record in nodes:
    if not isinstance(record, dict):
        continue
    raw_node = record.get("node")
    if isinstance(raw_node, bool) or not isinstance(raw_node, (int, str)):
        continue
    node = str(raw_node)
    links = record.get("links", [])
    if not node_pattern.fullmatch(node) or not isinstance(links, list) or node == excluded:
        continue
    candidates[node] = max(candidates.get(node, -1), len(links))

if not candidates:
    print("mckn: no valid keyed node is available", file=sys.stderr)
    raise SystemExit(1)
for node, count in sorted(candidates.items(), key=lambda item: (-item[1], int(item[0]))):
    print(node, count)
PYTHON
then
  error 'could not parse a usable keyed-node list'; exit 1
fi

BEST_NODE="$(/usr/bin/awk 'NR == 1 { print $1; exit }' "$TMP_LIST")"
if ! valid_node "$BEST_NODE"; then error 'statistics did not produce a valid remote node'; exit 1; fi
if ! "$ASTERISK_CLI" -rx "rpt fun $LOCAL_NODE *${MODE}${BEST_NODE}"; then error 'Asterisk CLI request failed; saved state was not changed'; exit 1; fi
if ! save_state "$BEST_NODE" "$MODE"; then error 'connection was requested but state could not be fully saved'; exit 1; fi
printf 'Requested mode %s connection from node %s to node %s.\n' "$MODE_IN" "$LOCAL_NODE" "$BEST_NODE"

