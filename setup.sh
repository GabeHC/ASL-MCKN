#!/usr/bin/env bash
set -Eeuo pipefail

REPO_RAW="https://raw.githubusercontent.com/GabeHC/ASL-MCKN/main"
MCKN_DST="/usr/local/sbin/mckn.sh"
STATE_BASE="/var/lib/asterisk/state"
RPTCONF="/etc/asterisk/rpt.conf"
MARK_BEGIN='; --- ASL-MCKN AUTO-PATCH BEGIN ---'
MARK_END='; --- ASL-MCKN AUTO-PATCH END ---'

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
valid_node() { [[ "$1" =~ ^[1-9][0-9]{0,6}$ ]]; }

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die 'run this installer as root (for example, sudo ./setup.sh)'
for command in awk chmod chown cp curl date grep id install mktemp mv sed; do
  command -v "$command" >/dev/null 2>&1 || die "required command is missing: $command"
done

printf '%s\n' '=== ASL-MCKN setup ===' 'Requirements: Bash, curl/TLS, flock (util-linux), awk and Python 3.'
printf '%s\n' '[*] Checking/installing dependencies...'
if command -v apt-get >/dev/null 2>&1; then
  apt-get update || die 'apt-get update failed'
  apt-get install -y curl util-linux gawk python3 ca-certificates || die 'dependency installation failed'
elif command -v pacman >/dev/null 2>&1; then
  pacman -Sy --noconfirm curl util-linux gawk python || die 'dependency installation failed'
else
  command -v curl >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v awk >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || die 'install curl, util-linux (flock), awk and Python 3 first'
fi
for command in curl flock awk python3; do command -v "$command" >/dev/null 2>&1 || die "dependency unavailable after installation: $command"; done

NODE=''
if [[ -r "$RPTCONF" ]]; then
  NODE="$(awk '
    /^[[:space:]]*\[/ { in_node=($0 ~ /^[[:space:]]*\[nodes[[:space:]]*\][[:space:]]*([;#].*)?$/); next }
    in_node && /^[[:space:]]*node[[:space:]]*=/ { sub(/^[^=]*=/, ""); gsub(/[[:space:]\r]/, ""); print; exit }
  ' "$RPTCONF")"
fi
if [[ -n "$NODE" ]] && ! valid_node "$NODE"; then NODE=''; fi
if [[ -z "$NODE" ]]; then read -r -p 'Enter your local AllStarLink node number: ' NODE || die 'could not read node number'; fi
valid_node "$NODE" || die 'node number must be a positive integer of 1 to 7 digits'

printf '%s\n' '[*] Downloading mckn.sh over HTTPS...'
DOWNLOAD="$(mktemp)" || die 'cannot create download temporary file'
trap 'rm -f -- "${DOWNLOAD:-}" "${TMP_OUT:-}"' EXIT
curl --fail --silent --show-error --location --max-time 30 --proto '=https' --tlsv1.2 "$REPO_RAW/mckn.sh" -o "$DOWNLOAD" || die 'download failed; installed script was not replaced'
[[ -s "$DOWNLOAD" ]] || die 'downloaded mckn.sh is empty'
bash -n "$DOWNLOAD" || die 'downloaded mckn.sh has a syntax error'
grep -q 'api.allstarlink.org/v1/stats/keyed' "$DOWNLOAD" || die 'download does not look like the expected MCKN script'

install -d -o root -g root -m 0755 /usr/local/sbin || die 'cannot prepare /usr/local/sbin'
install -o root -g root -m 0755 "$DOWNLOAD" "$MCKN_DST" || die 'could not install mckn.sh'
install -d -m 0755 "$STATE_BASE" || die "cannot prepare $STATE_BASE"
if id asterisk >/dev/null 2>&1; then chown asterisk:asterisk "$STATE_BASE" || die "cannot set ownership on $STATE_BASE"; fi

if [[ ! -f "$RPTCONF" ]]; then
  printf '[*] Installed mckn.sh. %s is absent, so no configuration was changed.\n' "$RPTCONF"
  printf '%s\n' '=== ASL-MCKN installation complete ==='
  exit 0
fi
ANSWER=Y
printf '\n'
read -r -p "Auto-patch $RPTCONF with C0-C4 macros for node $NODE? [Y/n] " ANSWER || ANSWER=n
ANSWER="${ANSWER:-Y}"
case "$ANSWER" in
  y|Y|yes|YES|Yes) ;;
  n|N|no|NO|No) printf '%s\n' '[*] Skipped rpt.conf patch.'; exit 0 ;;
  *) die 'answer yes or no' ;;
esac
[[ -w "$RPTCONF" ]] || die "$RPTCONF is not writable"

BACKUP="${RPTCONF}.bak.$(date +%Y%m%d-%H%M%S)"
cp -p -- "$RPTCONF" "$BACKUP" || die "could not back up rpt.conf to $BACKUP"
TMP_OUT="$(mktemp "${RPTCONF}.asl-mckn.XXXXXX")" || die 'cannot create temporary rpt.conf'
if ! awk -v node="$NODE" -v begin="$MARK_BEGIN" -v end="$MARK_END" '
  function print_block() {
    print begin
    print "C0=cmd,/usr/local/sbin/mckn.sh " node " 0   ; reconnect last node (same mode)"
    print "C1=cmd,/usr/local/sbin/mckn.sh " node " 1   ; disconnect last node"
    print "C2=cmd,/usr/local/sbin/mckn.sh " node " 2   ; monitor most connected node"
    print "C3=cmd,/usr/local/sbin/mckn.sh " node " 3   ; transceive most connected node"
    print "C4=cmd,/usr/local/sbin/mckn.sh " node " 4   ; local monitor most connected node (74)"
    print end
  }
  BEGIN { section=""; in_block=0; inserted=0; found=0; bad=0 }
  {
    line=$0
    if (in_block) { if (index(line,end)) in_block=0; next }
    if (line ~ /^[[:space:]]*\[/) {
      if (section == "functions" node && !inserted) { print_block(); inserted=1 }
      section=""
      if (line ~ /^[[:space:]]*\[functions[0-9]+\][[:space:]]*([;#].*)?$/) {
        candidate=line; sub(/^[[:space:]]*\[/,"",candidate); sub(/\].*/,"",candidate)
        if (candidate == "functions" node) { section=candidate; found=1 }
      }
      print line
      next
    }
    if (index(line,begin)) { in_block=1; next }
    if (section == "functions" node && line ~ /^[[:space:]]*C[0-4][[:space:]]*=/) { bad=1 }
    print line
  }
  END {
    if (section == "functions" node && !inserted) { print_block(); inserted=1 }
    if (!found) { print ""; print "[functions" node "]"; print_block() }
    if (bad) exit 3
  }
' "$RPTCONF" > "$TMP_OUT"; then
  die 'patch refused because C0-C4 already exist outside the managed block; backup is preserved'
fi
chown --reference="$RPTCONF" "$TMP_OUT" && chmod --reference="$RPTCONF" "$TMP_OUT" || die 'could not preserve rpt.conf ownership and permissions'
mv -f -- "$TMP_OUT" "$RPTCONF" || die 'could not replace rpt.conf; backup is preserved'
TMP_OUT=''
printf '[*] Patched rpt.conf. Backup: %s\n' "$BACKUP"
printf '\n%s\n' 'Reload app_rpt after reviewing the resulting configuration:' '  asterisk -rx "module reload app_rpt.so"' '=== ASL-MCKN installation complete ==='

