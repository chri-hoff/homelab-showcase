#!/usr/bin/env bash
# Off-site copy of the Nextcloud Borg repo to a Hetzner Storage Box (#202).
#   1. take the same lock as backup_nextcloud_borg.sh (never copy a repo Borg is writing)
#   2. list the local data/ objects (manifest) and compare with the last mirrored manifest
#   3. copy new data objects, then metadata (archives, index, config, keys) + --delete,
#      then delete the data objects that are gone locally
#   4. weekly: dry run, remote must match the local repo
#   5. Telegram notification
#
# Why a manifest (2026-12-08): every full rsync walk makes the Storage Box stat all ~1 M
# files, which takes ~3 h once its metadata cache is cold (measured: local file list 7 min,
# pass 2 3 h 26 min). Borg 2 data objects never change, they only appear and disappear, so
# the local listing tells exactly what to copy and delete. The box is walked only by the
# weekly check (and by a full run: no manifest yet, after a failed check, or FULL=1).
#
# Order: new objects first, so an interrupted run never leaves remote archives that point at
# missing data. Objects freed by "borg compact" are deleted only at the very end.
#
# Protection against a mirrored disaster (ransomware, broken repo, --delete) is NOT in this
# script: the Storage Box takes automatic snapshots, which can only be managed in the Hetzner
# Console, not over SSH. This host's key cannot delete them.
#
# No Borg passphrase needed: the repo is copied as-is (encrypted, repokey-aes-ocb).
# Requires: rsync, ssh, flock (util-linux), jq, curl, timeout (coreutils)

set -Eeuo pipefail

# -----------------------------
# Block 1: variables
# -----------------------------
BACKUP_NAME="offsite-nextcloud"
HOST="${HOSTNAME:-$(hostname -s)}"

LOCAL_REPO="/mnt/bk_nxc_data/nextcloud"
# Same lock file as backup_nextcloud_borg.sh (backup-<host>-nextcloud.lock)
LOCKFILE="/var/lock/backup-${HOST}-nextcloud.lock"
LOCK_WAIT=7200   # s; normally the 01:00 backup is long done when this starts

LOG_DIR="/data/backup/${HOST}/log"
LOG="${LOG_DIR}/${BACKUP_NAME}.log"
LOG_ZEILEN_MAX=2000

# Connection settings, root-only, NOT in the repo (Storage Box ID is private):
#   STORAGEBOX_USER=u123456-sub1
#   STORAGEBOX_HOST=u123456.your-storagebox.de
#   STORAGEBOX_DIR=nextcloud           # relative to the sub-account's base directory
#   RSYNC_BWLIMIT=                     # optional, KiB/s (rsync --bwlimit), empty = unlimited
#   MAX_RUNTIME=20h                    # optional, see below
#   VERIFY_EVERY_DAYS=7                # optional, days between full checks against the box
#   MAX_DELETE_PCT=10                  # optional, see Block 7
# One-off from the command line: FULL=1 (full rsync passes + check), VERIFY=1 (check only).
CONF_FILE="/opt/docker/secrets/offsite-storagebox.env"
SSH_KEY="/opt/docker/secrets/offsite_storagebox_ed25519"
KNOWN_HOSTS="/opt/docker/secrets/offsite_storagebox_known_hosts"

# Initial upload (~760 GB) takes more than one night. The run stops after MAX_RUNTIME so the
# lock is free again for the 01:00 Nextcloud backup; the next night continues where this one
# stopped (rsync --partial, already-copied objects are skipped). A stopped run counts as
# NOT successful (no "Skript beendet" line), so the system check keeps reporting until the
# copy is complete -- that is intended.
MAX_RUNTIME_DEFAULT="20h"

# State of the mirror. Lost (e.g. new host after DR) = the next run is a full one.
STATE_DIR="/var/lib/homelab-backup/${BACKUP_NAME}"
MANIFEST="${STATE_DIR}/data.manifest"   # "path<TAB>size" of every data/ object, sorted (C)
LAST_VERIFY="${STATE_DIR}/last-verify"  # mtime = last successful check against the box
VERIFY_EVERY_DAYS_DEFAULT=7
MAX_DELETE_PCT_DEFAULT=10

TELEGRAM_CRED_FILE="/opt/docker/secrets/vault-unseal-alert.env"

# Tells the Grafana rule "Ungewöhnlich viel ausgehender Traffic" that this upload is a
# known backup (node_exporter textfile collector, dir created by the Ansible role backup).
# Set to 1 while transferring, 0 in the EXIT trap. The rule only trusts it for 24 h after
# the start timestamp, so a run killed with SIGKILL cannot mute the alert for good.
METRIC_DIR="/var/lib/node_exporter/textfile"
METRIC_FILE="${METRIC_DIR}/backup_upload_${BACKUP_NAME}.prom"

START_TIME_EPOCH="$(date +%s)"
START_TIME_HUMAN="$(date '+%F %T')"
ERRORS=0
TIMED_OUT=0
UPLOAD_METRIC_SET=0

# -----------------------------
# Block 2: logging (same JSON format as the other backup scripts -> system-check.py)
# -----------------------------
json_escape() {
  local s=${1-}
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

log_json() {
  local level="$1" message="$2" ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"timestamp":"%s","level":"%s","job":"%s","host":"%s","message":"%s"}\n' \
    "$ts" "$(json_escape "$level")" "$(json_escape "$BACKUP_NAME")" \
    "$(json_escape "$HOST")" "$(json_escape "$message")" >> "$LOG"
  local prio=info
  case "$level" in ERROR) prio=err ;; WARN) prio=warning ;; esac
  logger -t "backup-${BACKUP_NAME}" -p "user.${prio}" -- "$message" 2>/dev/null || true
}

info()  { log_json "INFO" "$1"; printf '[INFO]  %s\n' "$1"; }
warn()  { log_json "WARN" "$1"; printf '[WARN]  %s\n' "$1" >&2; }
error() { ERRORS=$((ERRORS + 1)); log_json "ERROR" "$1"; printf '[ERROR] %s\n' "$1" >&2; }
fail()  { error "$1"; exit "${2:-1}"; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "$1 nicht gefunden (PATH=$PATH)"
}

# Atomic write (tmp + mv in the same dir), world-readable: node_exporter runs as nobody.
# Never fails the run -- without the file the alert may fire, which is the safe side.
write_upload_metric() {
  local running="$1" tmp
  [ -d "$METRIC_DIR" ] || { log_json "WARN" "Metrik-Verzeichnis fehlt: ${METRIC_DIR}"; return 0; }
  tmp="$(mktemp "${METRIC_DIR}/.backup_upload.XXXXXX")" || return 0
  {
    echo '# HELP homelab_backup_upload_running 1 while a known backup upload is transferring.'
    echo '# TYPE homelab_backup_upload_running gauge'
    echo "homelab_backup_upload_running{backup=\"${BACKUP_NAME}\"} ${running}"
    echo '# HELP homelab_backup_upload_started_timestamp_seconds Start of the current or last run.'
    echo '# TYPE homelab_backup_upload_started_timestamp_seconds gauge'
    echo "homelab_backup_upload_started_timestamp_seconds{backup=\"${BACKUP_NAME}\"} ${START_TIME_EPOCH}"
  } > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$METRIC_FILE" || rm -f "$tmp"
}

# -----------------------------
# Block 3: Telegram (never fails the run; token never on a command line)
# -----------------------------
send_telegram() {
  local text="$1"
  if [ ! -r "$TELEGRAM_CRED_FILE" ]; then
    log_json "WARN" "Telegram-Credentials nicht lesbar (${TELEGRAM_CRED_FILE}) -- keine Benachrichtigung"
    return 0
  fi
  (
    set +e
    # shellcheck disable=SC1090
    . "$TELEGRAM_CRED_FILE"
    TG_CHAT="$TELEGRAM_CHAT_ID" TG_TEXT="$text" \
      jq -n '{chat_id: env.TG_CHAT, text: env.TG_TEXT}' \
      | curl -fsS -K <(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN") \
          -H "Content-Type: application/json" --data-binary @- >/dev/null
  ) || log_json "WARN" "Telegram-Benachrichtigung fehlgeschlagen"
}

# -----------------------------
# Block 4: cleanup / EXIT trap
# -----------------------------
cleanup() {
  local rc=$?
  [ "$UPLOAD_METRIC_SET" -eq 1 ] && write_upload_metric 0
  if [ -f "$LOG" ]; then
    tail -n "$LOG_ZEILEN_MAX" "$LOG" > "${LOG}.tmp" && mv "${LOG}.tmp" "$LOG" || true
  fi

  local end_human duration title status
  end_human="$(date '+%F %T')"
  duration="$(( $(date +%s) - START_TIME_EPOCH ))"

  if [ "$rc" -eq 0 ] && [ "$ERRORS" -eq 0 ]; then
    title="✅ Nextcloud Off-site-Kopie aktuell"
    status="Erfolgreich"
  elif [ "$TIMED_OUT" -eq 1 ]; then
    title="⏸️ Nextcloud Off-site-Kopie unvollständig"
    status="Laufzeitlimit erreicht, wird nächste Nacht fortgesetzt"
  else
    title="❌ Nextcloud Off-site-Kopie fehlgeschlagen"
    status="Fehlgeschlagen (rc=${rc}, Fehler=${ERRORS})"
  fi

  send_telegram "${title}

Host:   ${HOST}
Status: ${status}
${SUMMARY:-}
Start: ${START_TIME_HUMAN}
Ende:  ${end_human}
Dauer: $((duration / 3600))h $((duration % 3600 / 60))m"

  if [ "$rc" -eq 0 ]; then
    log_json "INFO" "Skript beendet"
  else
    log_json "ERROR" "Skript beendet mit Fehlercode ${rc}"
  fi
  exit "$rc"
}
trap cleanup EXIT

# -----------------------------
# Block 5: preconditions
# -----------------------------
# Append, never truncate: a run takes hours, and an empty log during that time made the
# system check report "no success ever" (2026-12-02). Trimmed to LOG_ZEILEN_MAX on exit.
mkdir -p "$LOG_DIR"

require_cmd rsync
require_cmd ssh
require_cmd flock
require_cmd jq
require_cmd timeout

[ -r "$CONF_FILE" ]   || fail "Konfiguration nicht lesbar: $CONF_FILE"
[ -r "$SSH_KEY" ]     || fail "SSH-Key nicht lesbar: $SSH_KEY"
[ -s "$KNOWN_HOSTS" ] || fail "known_hosts fehlt oder ist leer: $KNOWN_HOSTS"
# shellcheck disable=SC1090
. "$CONF_FILE"
: "${STORAGEBOX_USER:?STORAGEBOX_USER fehlt in $CONF_FILE}"
: "${STORAGEBOX_HOST:?STORAGEBOX_HOST fehlt in $CONF_FILE}"
STORAGEBOX_DIR="${STORAGEBOX_DIR:-nextcloud}"
MAX_RUNTIME="${MAX_RUNTIME:-$MAX_RUNTIME_DEFAULT}"
VERIFY_EVERY_DAYS="${VERIFY_EVERY_DAYS:-$VERIFY_EVERY_DAYS_DEFAULT}"
MAX_DELETE_PCT="${MAX_DELETE_PCT:-$MAX_DELETE_PCT_DEFAULT}"
FULL="${FULL:-0}"
VERIFY="${VERIFY:-0}"
case "${VERIFY_EVERY_DAYS}${MAX_DELETE_PCT}" in
  *[!0-9]* | "") fail "VERIFY_EVERY_DAYS/MAX_DELETE_PCT müssen Zahlen sein" ;;
esac

# A missing or empty source must never reach "rsync --delete" (it would empty the copy;
# the snapshots would still have it, but that is the last line, not the first).
[ -d "$LOCAL_REPO" ] || fail "Lokales Repo fehlt: $LOCAL_REPO (Platte nicht gemountet?)"
[ -e "$LOCAL_REPO/config" ] \
  || fail "Lokales Repo sieht nicht wie ein Borg-Repo aus (kein config/): $LOCAL_REPO"

exec 9>"$LOCKFILE"
info "Warte auf Lock ${LOCKFILE} (max. ${LOCK_WAIT}s)"
flock -w "$LOCK_WAIT" 9 || fail "Lock nicht bekommen -- läuft das Nextcloud-Backup noch?"

info "=== Start Off-site-Kopie Nextcloud ==="
write_upload_metric 1
UPLOAD_METRIC_SET=1
info "Quelle: ${LOCAL_REPO}"
info "Ziel:   Storage Box, Verzeichnis ${STORAGEBOX_DIR}"
info "Limit:  ${MAX_RUNTIME}${RSYNC_BWLIMIT:+, ${RSYNC_BWLIMIT} KiB/s}"

# Storage Box: SSH/rsync on port 23. BatchMode = never prompt; StrictHostKeyChecking with
# our own known_hosts = a changed host key fails the run instead of being accepted.
SSH_CMD="ssh -p 23 -i ${SSH_KEY} -o IdentitiesOnly=yes -o BatchMode=yes"
SSH_CMD+=" -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${KNOWN_HOSTS}"
SSH_CMD+=" -o ServerAliveInterval=30 -o ServerAliveCountMax=6"
REMOTE="${STORAGEBOX_USER}@${STORAGEBOX_HOST}:${STORAGEBOX_DIR}/"

RSYNC_OPTS=(-a --partial --partial-dir=.rsync-partial --timeout=600
            --exclude=/locks/ --exclude=/.rsync-partial/ -e "$SSH_CMD")
if [ -n "${RSYNC_BWLIMIT:-}" ]; then RSYNC_OPTS+=(--bwlimit="$RSYNC_BWLIMIT"); fi

# One deadline for both passes. MAX_RUNTIME: seconds, or with suffix m / h.
to_seconds() {
  case "$1" in
    *[!0-9hm]* | "" | h | m) return 1 ;;
    *h) echo $(( ${1%h} * 3600 )) ;;
    *m) echo $(( ${1%m} * 60 )) ;;
    *)  echo "$1" ;;
  esac
}
MAX_RUNTIME_S="$(to_seconds "$MAX_RUNTIME")" || fail "MAX_RUNTIME ungültig: ${MAX_RUNTIME}"
DEADLINE=$(( START_TIME_EPOCH + MAX_RUNTIME_S ))

# Runs rsync with the remaining time; rc 124 = time limit -> TIMED_OUT, ends the run.
run_rsync() {
  local desc="$1" left rc=0 tmp line
  shift
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -le 60 ]; then
    TIMED_OUT=1
    fail "Laufzeitlimit vor ${desc} erreicht" 3
  fi
  tmp="$(mktemp)"
  timeout --signal=TERM --kill-after=120 "$left" rsync "${RSYNC_OPTS[@]}" "$@" >"$tmp" 2>&1 || rc=$?
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if [ "$rc" -eq 0 ]; then log_json "INFO" "${desc}: ${line}"; else log_json "ERROR" "${desc}: ${line}"; fi
  done < "$tmp"
  rm -f "$tmp"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    TIMED_OUT=1
    fail "${desc}: Laufzeitlimit (${MAX_RUNTIME}) erreicht" 3
  fi
  [ "$rc" -eq 0 ] || fail "${desc} fehlgeschlagen (rsync rc=${rc})"
}

# -----------------------------
# Block 6: manifest -- what is in data/ now, and what changed since the last mirror
# -----------------------------
# Taken under the lock, so it is exactly the state this run mirrors. Saved as the new
# manifest only when the run succeeds; a failed run repeats the same diff next night
# (already-copied objects are skipped by rsync's size/mtime check, deletes are idempotent).
[ -d "$LOCAL_REPO/data" ] || fail "Kein data/-Verzeichnis im Repo: $LOCAL_REPO"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
NEW_MANIFEST="${MANIFEST}.new"
ADDED="${STATE_DIR}/added.list"
REMOVED="${STATE_DIR}/removed.list"

info "Lese lokales Repo (data/)"
( cd "$LOCAL_REPO" && find data -type f -printf '%p\t%s\n' ) | LC_ALL=C sort > "$NEW_MANIFEST"
N_NEW="$(wc -l < "$NEW_MANIFEST")"
[ "$N_NEW" -gt 0 ] || fail "Keine Datenobjekte im lokalen Repo gefunden -- Abbruch"
DATA_SIZE="$(awk -F'\t' '{s += $2} END {printf "%.0f GB", s / 1e9}' "$NEW_MANIFEST")"
info "Lokal: ${N_NEW} Datenobjekte, ${DATA_SIZE}"

MODE=incremental
if [ "$FULL" = 1 ]; then
  MODE=full; MODE_REASON="FULL=1"
elif [ ! -s "$MANIFEST" ]; then
  MODE=full; MODE_REASON="kein Manifest vom letzten Lauf"
fi

DO_VERIFY=0
if [ "$MODE" = full ] || [ "$VERIFY" = 1 ] || [ ! -e "$LAST_VERIFY" ]; then
  DO_VERIFY=1
# 2 h slack, so a weekly check that took a little longer does not drift to 8 days
elif [ -n "$(find "$LAST_VERIFY" -mmin +$(( VERIFY_EVERY_DAYS * 1440 - 120 )))" ]; then
  DO_VERIFY=1
fi

# -----------------------------
# Block 7: copy
# -----------------------------
if [ "$MODE" = full ]; then
  info "Vollständiger Lauf (${MODE_REASON}): zwei Durchläufe über die ganze Storage Box"
  info "Durchlauf 1: neue Datenobjekte"
  run_rsync "rsync data" --stats --ignore-existing "$LOCAL_REPO/data" "$REMOTE"
  info "Durchlauf 2: Metadaten + gelöschte Objekte"
  run_rsync "rsync full" --stats --delete --delete-after "$LOCAL_REPO/" "$REMOTE"
  COPY_TEXT="vollständig (${MODE_REASON})"
else
  # Sorted by path: TAB sorts before every character of a path, so cutting the size off
  # keeps the order comm needs. A changed size counts as "new" (rsync copies it again).
  LC_ALL=C comm -13 "$MANIFEST" "$NEW_MANIFEST" | cut -f1 > "$ADDED"
  LC_ALL=C comm -23 <(cut -f1 "$MANIFEST") <(cut -f1 "$NEW_MANIFEST") > "$REMOVED"
  N_OLD="$(wc -l < "$MANIFEST")"
  N_ADDED="$(wc -l < "$ADDED")"
  N_REMOVED="$(wc -l < "$REMOVED")"
  info "Seit dem letzten Lauf: ${N_ADDED} neu, ${N_REMOVED} gelöscht"

  # A compact after a normal prune frees a few hundred objects. A large share of the repo
  # gone at once looks like a broken or emptied local repo -- do not mirror that blindly.
  if [ $(( N_REMOVED * 100 )) -gt $(( N_OLD * MAX_DELETE_PCT )) ]; then
    fail "${N_REMOVED} von ${N_OLD} Datenobjekten lokal verschwunden (> ${MAX_DELETE_PCT} %) -- nichts gelöscht. Wenn gewollt: einmal mit FULL=1 starten"
  fi

  if [ "$N_ADDED" -gt 0 ]; then
    info "Schritt 1: neue Datenobjekte"
    run_rsync "rsync neu" --stats --files-from="$ADDED" "$LOCAL_REPO/" "$REMOTE"
  fi
  # Everything outside data/ is a few dozen files: a normal walk with --delete is cheap.
  # Excluded paths are never deleted on the remote (no --delete-excluded).
  info "Schritt 2: Metadaten"
  run_rsync "rsync meta" --stats --delete --exclude=/data/ "$LOCAL_REPO/" "$REMOTE"
  if [ "$N_REMOVED" -gt 0 ]; then
    info "Schritt 3: gelöschte Datenobjekte entfernen"
    run_rsync "rsync löschen" --stats --files-from="$REMOVED" --delete-missing-args \
      "$LOCAL_REPO/" "$REMOTE"
  fi
  COPY_TEXT="${N_ADDED} neu, ${N_REMOVED} gelöscht"
fi

# -----------------------------
# Block 8: verify -- remote must match (file list, size, mtime); weekly and after a full run
# -----------------------------
# Attribute-only changes on directories (".d..t......") are ignored: deletes and new objects
# change directory times, which the copy steps do not keep in sync.
# Same deadline as the copy, not a fixed 30 min: a full walk of the box takes ~3 h with a
# cold cache, the fixed limit failed three runs (2026-12-02).
if [ "$DO_VERIFY" -eq 1 ]; then
  info "Abgleich: Unterschiede zwischen lokal und Storage Box"
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -le 60 ]; then
    TIMED_OUT=1
    fail "Laufzeitlimit vor Abgleich erreicht" 3
  fi
  DIFF_FILE="$(mktemp)"
  rc=0
  timeout --signal=TERM --kill-after=120 "$left" rsync "${RSYNC_OPTS[@]}" --dry-run --delete --itemize-changes \
    "$LOCAL_REPO/" "$REMOTE" > "$DIFF_FILE" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    # Output first, then delete: before, the reason was thrown away unread.
    while IFS= read -r line || [ -n "$line" ]; do
      if [ -n "$line" ]; then log_json "ERROR" "Abgleich: ${line}"; fi
    done < <(tail -n 20 "$DIFF_FILE")
    rm -f "$DIFF_FILE"
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      TIMED_OUT=1
      fail "Abgleich: Laufzeitlimit (${MAX_RUNTIME}) erreicht" 3
    fi
    fail "Abgleich fehlgeschlagen (rsync rc=${rc})"
  fi
  DIFFS="$(command grep -cv '^\.d' "$DIFF_FILE" || true)"
  if [ "$DIFFS" -ne 0 ]; then
    command grep -v '^\.d' "$DIFF_FILE" | head -n 20 | while IFS= read -r line; do log_json "ERROR" "Abgleich: ${line}"; done
    rm -f "$DIFF_FILE"
    # The manifest no longer describes the box: next run is a full one, which repairs it.
    rm -f "$MANIFEST"
    fail "Storage Box weicht vom lokalen Repo ab (${DIFFS} Einträge) -- nächster Lauf ist vollständig"
  fi
  rm -f "$DIFF_FILE"
  touch "$LAST_VERIFY"
  info "Abgleich OK: Storage Box entspricht dem lokalen Repo"
  VERIFY_TEXT="OK"
else
  VERIFY_TEXT="nicht fällig (letzter: $(date -r "$LAST_VERIFY" '+%d.%m.%Y'))"
fi

mv "$NEW_MANIFEST" "$MANIFEST"
rm -f "$ADDED" "$REMOVED"

SUMMARY="Daten:  ${N_NEW} Objekte, ${DATA_SIZE}
Kopie:  ${COPY_TEXT}
Abgleich: ${VERIFY_TEXT}
"
info "=== Off-site-Kopie Nextcloud abgeschlossen ==="
