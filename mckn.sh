#!/usr/bin/env bash
set -Eeuo pipefail

# MCKN - Most Connected Keyed Node
# Usage: mckn.sh [local_node] [mode] [number_to_skip]
# Modes: 0 reconnect, 1 disconnect, 2 monitor, 3 transceive, 4/74 local monitor

VERSION="2.3"
NODE="${1:-50445}"
MODE_IN="${2:-2}"
SKIP_COUNT="${3:-3}"
ASTERISK="/usr/sbin/asterisk"
STATS_URL="https://api.allstarlink.org/v1/stats/keyed"
STATE_BASE="/var/lib/asterisk/state"
HISTORY_TTL=43200

error() { printf 'mckn: %s\n' "$*" >&2; }
log() { printf '%s %s\n' "$(/usr/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" | /usr/bin/tee -a "$LOG_FILE"; }
valid_node() { [[ "$1" =~ ^[1-9][0-9]{0,6}$ ]]; }

if ! valid_node "$NODE"; then error 'local node must be a positive node number (1-7 digits)'; exit 2; fi
case "$MODE_IN" in 0|1|2|3|4|74) ;; *) error "invalid mode: $MODE_IN (valid: 0, 1, 2, 3, 4, 74)"; exit 2 ;; esac
if [[ ! "$SKIP_COUNT" =~ ^[1-9][0-9]{0,2}$ ]] || (( 10#$SKIP_COUNT > 100 )); then
    error 'number_to_skip must be an integer from 1 to 100'
    exit 2
fi
MODE="$MODE_IN"
[[ "$MODE" == 4 ]] && MODE=74

STATE_DIR="${STATE_BASE}/${NODE}"
LAST_NODE_FILE="${STATE_DIR}/last_connected_node.txt"
LAST_MODE_FILE="${STATE_DIR}/last_mode.txt"
LOG_FILE="${STATE_DIR}/mckn.log"
LOCK_FILE="${STATE_DIR}/mckn.lock"

umask 077
[[ ! -L "$STATE_DIR" ]] || { error 'state directory must not be a symbolic link'; exit 1; }
/usr/bin/install -d -m 0750 "$STATE_DIR" || { error "cannot prepare $STATE_DIR"; exit 1; }

for cmd in /usr/bin/curl /usr/bin/flock /usr/bin/awk /usr/bin/stat /usr/bin/head /usr/bin/mktemp /usr/bin/mv /usr/bin/chmod /usr/bin/rm /usr/bin/date /usr/bin/tee; do
    [[ -x "$cmd" ]] || { error "required command is missing: $cmd"; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { error 'Python 3 is required'; exit 1; }
[[ -x "$ASTERISK" ]] || { error "Asterisk command not found: $ASTERISK"; exit 1; }

for state_file in "$LAST_NODE_FILE" "$LAST_MODE_FILE" "$LOG_FILE" "$LOCK_FILE"; do
    if [[ -L "$state_file" ]]; then error "refusing symbolic-link state path: $state_file"; exit 1; fi
done

exec 9>"$LOCK_FILE" || { error 'cannot open lock file'; exit 1; }
/usr/bin/chmod 0600 "$LOCK_FILE" || { error 'cannot secure lock file'; exit 1; }
if ! /usr/bin/flock -n 9; then error 'another MCKN process is running'; exit 1; fi

log "MCKN v${VERSION}: local node $NODE, mode $MODE_IN, recent-node skip count $SKIP_COUNT"

if [[ -e "$LAST_NODE_FILE" && ( ! -f "$LAST_NODE_FILE" || -L "$LAST_NODE_FILE" ) ]]; then
    error 'node history must be a regular file'
    exit 1
fi
if [[ -e "$LAST_MODE_FILE" && ( ! -f "$LAST_MODE_FILE" || -L "$LAST_MODE_FILE" ) ]]; then
    error 'last-mode state must be a regular file'
    exit 1
fi

if [[ -f "$LAST_NODE_FILE" ]]; then
    FILE_TIME="$(/usr/bin/stat -c %Y "$LAST_NODE_FILE")" || { error 'cannot read node-history timestamp'; exit 1; }
    NOW="$(/usr/bin/date +%s)"
    AGE=$((NOW - FILE_TIME))
    if (( AGE > HISTORY_TTL )); then
        log 'Node history is older than 12 hours; clearing previous selections.'
        : > "$LAST_NODE_FILE" || { error 'cannot clear expired node history'; exit 1; }
        /usr/bin/chmod 0640 "$LAST_NODE_FILE"
    fi
fi

LAST_NODE=''
if [[ -s "$LAST_NODE_FILE" ]]; then
    IFS= read -r LAST_NODE < "$LAST_NODE_FILE" || [[ -n "$LAST_NODE" ]]
    valid_node "$LAST_NODE" || { error 'saved node history contains an invalid node number'; exit 1; }
fi
LAST_MODE=2
if [[ -f "$LAST_MODE_FILE" ]]; then
    IFS= read -r LAST_MODE < "$LAST_MODE_FILE" || [[ -n "$LAST_MODE" ]]
    case "$LAST_MODE" in 2|3|74) ;; *) LAST_MODE=2 ;; esac
fi

ast() { "$ASTERISK" -rx "$1"; }

atomic_write() {
    local destination="$1" value="$2" tmp
    tmp="$(/usr/bin/mktemp "${destination}.tmp.XXXXXX")" || return 1
    if ! printf '%s\n' "$value" > "$tmp" || ! /usr/bin/chmod 0640 "$tmp" || ! /usr/bin/mv -f -- "$tmp" "$destination"; then
        /usr/bin/rm -f -- "$tmp"
        return 1
    fi
}

update_history() {
    local target="$1" tmp
    tmp="$(/usr/bin/mktemp "${STATE_DIR}/lastnodes.XXXXXX")" || return 1
    {
        printf '%s\n' "$target"
        if [[ -f "$LAST_NODE_FILE" ]]; then /usr/bin/cat "$LAST_NODE_FILE"; fi
    } | /usr/bin/awk -v limit="$SKIP_COUNT" 'length($0) <= 7 && $0 ~ /^[1-9][0-9]*$/ && !seen[$0]++ { n++; if (n <= limit) print }' > "$tmp" || {
        /usr/bin/rm -f -- "$tmp"
        return 1
    }
    if [[ ! -s "$tmp" ]] || ! /usr/bin/chmod 0640 "$tmp" || ! /usr/bin/mv -f -- "$tmp" "$LAST_NODE_FILE"; then
        /usr/bin/rm -f -- "$tmp"
        return 1
    fi
}

connect_node() {
    local target="$1" connect_mode="$2"
    valid_node "$target" || { error "refusing invalid remote node: $target"; return 1; }
    log "Selecting node $target"
    if ! ast "rpt fun $NODE *${connect_mode}${target}"; then
        log "ERROR: Asterisk command failed for node $target"
        return 1
    fi
    if ! update_history "$target"; then log 'WARNING: Could not safely update node history.'; fi
    if ! atomic_write "$LAST_MODE_FILE" "$connect_mode"; then log 'WARNING: Could not safely update last mode.'; fi
    log "Connection command sent to node $target"
}

if [[ "$MODE" == 1 ]]; then
    log "Disconnecting the current/last connection from node $NODE"
    ast "rpt fun $NODE *1"
    exit $?
fi

if [[ "$MODE" == 0 ]]; then
    if [[ -z "$LAST_NODE" ]]; then log 'No previous node is saved.'; exit 1; fi
    log "Reconnecting to previously selected node $LAST_NODE"
    connect_node "$LAST_NODE" "$LAST_MODE"
    exit $?
fi

TMP_JSON="$(/usr/bin/mktemp)" || { error 'cannot create statistics temporary file'; exit 1; }
TMP_LIST="$(/usr/bin/mktemp)" || { /usr/bin/rm -f -- "$TMP_JSON"; error 'cannot create candidate temporary file'; exit 1; }
cleanup() { /usr/bin/rm -f -- "$TMP_JSON" "$TMP_LIST"; }
trap cleanup EXIT

log 'Downloading AllStarLink keyed-node statistics'
if ! /usr/bin/curl --fail --silent --show-error --location --connect-timeout 15 --max-time 60 --proto '=https' --tlsv1.2 "$STATS_URL" -o "$TMP_JSON"; then
    log 'ERROR: Unable to download keyed-node statistics over HTTPS.'
    exit 1
fi
if [[ ! -s "$TMP_JSON" ]]; then log 'ERROR: Downloaded statistics file is empty.'; exit 1; fi

log 'Parsing keyed-node statistics'
if ! python3 - "$TMP_JSON" > "$TMP_LIST" <<'PYTHON'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
except (OSError, UnicodeError, json.JSONDecodeError) as exc:
    print(f"ERROR: Cannot read JSON: {exc}", file=sys.stderr)
    raise SystemExit(1)

nodes = data.get("nodes") if isinstance(data, dict) else None
if not isinstance(nodes, list):
    print("ERROR: Missing or invalid nodes array.", file=sys.stderr)
    raise SystemExit(2)

results = {}
for entry in nodes:
    if not isinstance(entry, dict):
        continue
    node, links = entry.get("node"), entry.get("links", [])
    if isinstance(node, bool) or not isinstance(node, (int, str)) or not isinstance(links, list):
        continue
    node = str(node)
    if not node.isascii() or not node.isdigit() or not (1 <= len(node) <= 7) or node.startswith("0"):
        continue
    results[node] = max(results.get(node, -1), len(links))

if not results:
    print("ERROR: No numeric candidate nodes found.", file=sys.stderr)
    raise SystemExit(3)
for node, count in sorted(results.items(), key=lambda item: (-item[1], int(item[0]))):
    print(node, count)
PYTHON
then
    log 'ERROR: Unable to parse keyed-node statistics.'
    exit 1
fi
if [[ ! -s "$TMP_LIST" ]]; then log 'ERROR: No candidate nodes found.'; exit 1; fi

log 'Candidate ranking (node / connected entries):'
while read -r candidate count; do log "  $candidate / $count"; done < "$TMP_LIST"

SELECTED_NODE=''
SELECTED_COUNT=''
while read -r candidate count; do
    valid_node "$candidate" || continue
    [[ "$candidate" == "$NODE" ]] && continue
    if [[ -f "$LAST_NODE_FILE" ]] && /usr/bin/grep -qxF -- "$candidate" "$LAST_NODE_FILE"; then
        log "Skipping recently selected node $candidate"
        continue
    fi
    SELECTED_NODE="$candidate"
    SELECTED_COUNT="$count"
    break
done < "$TMP_LIST"

if [[ -z "$SELECTED_NODE" ]]; then log 'No eligible candidate node found.'; exit 1; fi
log "Highest-ranked available candidate: $SELECTED_NODE"
log "Connected entries: $SELECTED_COUNT"
connect_node "$SELECTED_NODE" "$MODE"

