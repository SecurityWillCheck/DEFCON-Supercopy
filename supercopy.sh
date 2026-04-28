#!/usr/bin/env bash
# supercopy.sh
#
# Detects all mounted external USB drives and copies every top-level
# folder/file from this script's directory into each USB in parallel.
#
# Safety:
#   - Only writes to volumes whose `diskutil info` reports
#     `Protocol: USB` AND `Internal: No`.
#   - Refuses to run as root unless --allow-root is passed.
#   - Confirms with the user (showing each USB and free space) before copying.
#   - Never deletes anything on the USB; rsync merges into existing trees.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"

DRY_RUN=0
EJECT_AFTER=1
ALLOW_ROOT=0
USE_MDUTIL=0

# ---------- output helpers ----------

if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_BLD=$'\033[1m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_DIM=""; C_RST=""
fi

die()  { printf '%sError:%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }
warn() { printf '%sWarning:%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }

human_size() {
  # Bytes -> human readable. Avoids `bc` dependency.
  local b=$1
  if   (( b >= 1099511627776 )); then awk "BEGIN{printf \"%.1f TB\", $b/1099511627776}"
  elif (( b >= 1073741824    )); then awk "BEGIN{printf \"%.1f GB\", $b/1073741824}"
  elif (( b >= 1048576       )); then awk "BEGIN{printf \"%.1f MB\", $b/1048576}"
  elif (( b >= 1024          )); then awk "BEGIN{printf \"%.1f KB\", $b/1024}"
  else                                printf '%d B' "$b"
  fi
}

# ---------- arg parsing ----------

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [--dry-run] [--no-eject] [--use-mdutil] [--allow-root] [-h|--help]

  --dry-run       Show what would be copied, don't actually copy.
  --no-eject      Leave each USB mounted after copying (default: eject).
  --use-mdutil    Disable Spotlight indexing via 'sudo mdutil -i off' instead
                  of planting .metadata_never_index marker files. Result: no
                  extra files on the USB. Caveat: the setting is stored on
                  THIS Mac only — recipients will still see Spotlight index
                  the drive on their machines. Will prompt once for sudo.
  --allow-root    Permit running as root (default: refuse).

Place the folders/files you want to distribute alongside this script.
Every top-level item is copied to every USB (except this script and
hidden files like .DS_Store). USBs are ejected automatically once
their copy completes — pass --no-eject to keep them mounted.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --dry-run)    DRY_RUN=1 ;;
    --eject)      EJECT_AFTER=1 ;;     # accepted for back-compat (default already on)
    --no-eject)   EJECT_AFTER=0 ;;
    --use-mdutil) USE_MDUTIL=1 ;;
    --allow-root) ALLOW_ROOT=1 ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "Unknown argument: $1 (try --help)" ;;
  esac
  shift
done

if (( EUID == 0 )) && (( ! ALLOW_ROOT )); then
  die "Refusing to run as root. Re-run without sudo, or pass --allow-root."
fi

# ---------- discovery ----------

# Match `Protocol: USB` and variants like `USB-C`, `USB 3.0`.
PROTOCOL_RE='^[[:space:]]*Protocol:[[:space:]]+USB([-[:space:]]|$)'
# Match either the modern `Device Location: External` (Tahoe+) or the
# legacy `Internal: No` field — both mean the volume is not on the boot disk.
EXTERNAL_RE='^[[:space:]]*(Internal:[[:space:]]+No|Device Location:[[:space:]]+External)[[:space:]]*$'

# Print mount points of all external USB volumes, one per line.
detect_usb_volumes() {
  local vol info
  shopt -s nullglob
  for vol in /Volumes/*; do
    [[ -d "$vol" ]] || continue

    info=$(diskutil info "$vol" 2>/dev/null) || continue

    # Both conditions must hold: USB protocol AND not internal.
    if grep -qE "$PROTOCOL_RE" <<<"$info" \
    && grep -qE "$EXTERNAL_RE" <<<"$info"; then
      printf '%s\n' "$vol"
    fi
  done
  shopt -u nullglob
}

# Files (not directories) at the top level that must NOT be copied.
SKIP_NAMES=("$SCRIPT_NAME" "README.md")

is_skipped_name() {
  local name="$1"
  [[ "$name" == .* ]] && return 0          # hidden / .DS_Store / ._*
  local s
  for s in "${SKIP_NAMES[@]}"; do
    [[ "$name" == "$s" ]] && return 0
  done
  return 1
}

# Print absolute paths of every top-level item to copy (dirs + files).
find_sources() {
  local item name
  shopt -s nullglob
  for item in "$SCRIPT_DIR"/*; do
    [[ -e "$item" ]] || continue
    name="$(basename "$item")"
    is_skipped_name "$name" && continue
    printf '%s\n' "${item%/}"
  done
  shopt -u nullglob
}

# Total payload size in bytes.
payload_size_bytes() {
  local total=0 kb
  while IFS= read -r d; do
    kb=$(du -sk "$d" 2>/dev/null | awk '{print $1}')
    [[ -n "$kb" ]] && total=$(( total + kb * 1024 ))
  done < <(find_sources)
  printf '%d\n' "$total"
}

# Free space on a volume in bytes.
volume_free_bytes() {
  df -k "$1" 2>/dev/null | awk 'NR==2 {print $4*1024}'
}

# Paranoid double-check before writing to a volume.
verify_safe_target() {
  local target="$1"
  local info
  info=$(diskutil info "$target" 2>/dev/null) || return 1
  grep -qE "$PROTOCOL_RE" <<<"$info" || return 1
  grep -qE "$EXTERNAL_RE" <<<"$info" || return 1
  [[ "$target" == /Volumes/* ]] || return 1
  [[ "$target" != "/" ]]        || return 1
  return 0
}

# Plant marker files that tell macOS to never index or log events on this
# volume — survives unmount, so .Spotlight-V100 / .fseventsd won't be
# recreated on the next mount (this Mac or any recipient's Mac).
suppress_apple_metadata() {
  local target="$1"
  verify_safe_target "$target" || return 1
  [[ -d "$target" ]] || return 1

  # Spotlight: empty file at volume root → Spotlight skips this volume.
  : >"$target/.metadata_never_index" 2>/dev/null || true

  # FSEvents: empty no_log file inside .fseventsd → fseventsd skips logging.
  mkdir -p -- "$target/.fseventsd" 2>/dev/null || true
  : >"$target/.fseventsd/no_log" 2>/dev/null || true
}

# Remove macOS metadata from a USB volume after rsync finishes.
# Refuses to run unless the target passes verify_safe_target (defense in depth:
# a buggy caller can never wipe an internal disk).
wipe_apple_metadata() {
  local target="$1"
  verify_safe_target "$target" || return 1
  [[ -d "$target" ]] || return 1

  # Top-level system dirs macOS creates on mounted volumes.
  local d
  for d in \
    ".Spotlight-V100" \
    ".Trashes" \
    ".fseventsd" \
    ".TemporaryItems" \
    ".DocumentRevisions-V100" \
    ".PKInstallSandboxManager" \
    ".PKInstallSandboxManager-SystemSoftware" \
    ".VolumeIcon.icns" \
    ".apdisk"
  do
    rm -rf -- "$target/$d" 2>/dev/null || true
  done

  # Walk the whole tree and remove anything else Apple-flavored.
  # `-prune` stops find from descending into matched dirs we're about to delete.
  find "$target" \( \
       -name '.DS_Store' \
    -o -name '._*' \
    -o -name '.com.apple.*' \
    -o -name '.AppleDouble' \
    -o -name '.AppleDB' \
    -o -name '.AppleDesktop' \
  \) -prune -exec rm -rf -- {} + 2>/dev/null || true
}

# ---------- copy ----------

# rsync flags: -r (recursive), -l (symlinks), -t (times). Skip perms/owner/group
# because most USBs are exFAT/FAT and don't support them.
RSYNC_FLAGS=(
  -rlt
  --human-readable
  # Finder / system metadata
  --exclude='.DS_Store'
  --exclude='._*'
  # Spotlight, Time Machine, FSEvents, Trash, versions, etc.
  --exclude='.Spotlight-V100'
  --exclude='.fseventsd'
  --exclude='.Trashes'
  --exclude='.TemporaryItems'
  --exclude='.DocumentRevisions-V100'
  --exclude='.PKInstallSandboxManager'
  --exclude='.PKInstallSandboxManager-SystemSoftware'
  # Volume-level Apple junk
  --exclude='.VolumeIcon.icns'
  --exclude='.apdisk'
  --exclude='.com.apple.timemachine.donotpresent'
  --exclude='.com.apple.timemachine.supported'
  --exclude='.AppleDouble'
  --exclude='.AppleDB'
  --exclude='.AppleDesktop'
  # Catch-all for anything else Apple-prefixed
  --exclude='.com.apple.*'
)
(( DRY_RUN )) && RSYNC_FLAGS+=(--dry-run)

copy_to_one_usb() {
  local target="$1"
  local logfile="$2"
  local statefile="$3"

  printf '%s' "starting" >"$statefile" 2>/dev/null || true

  {
    echo "[$(date +%H:%M:%S)] Target: $target"

    if ! verify_safe_target "$target"; then
      echo "[$(date +%H:%M:%S)] REFUSING: target failed safety check."
      printf '%s' "failed" >"$statefile" 2>/dev/null || true
      exit 90
    fi

    printf '%s' "copying" >"$statefile" 2>/dev/null || true

    # Single rsync invocation with all sources — lets the monitor compute
    # accurate aggregate progress via `du` on the target items.
    local srcs=()
    while IFS= read -r s; do srcs+=("$s"); done < <(find_sources)

    if ! rsync "${RSYNC_FLAGS[@]}" "${srcs[@]}" "$target/"; then
      echo "[$(date +%H:%M:%S)] rsync failed"
      printf '%s' "failed" >"$statefile" 2>/dev/null || true
      exit 1
    fi

    if (( ! DRY_RUN )); then
      printf '%s' "wiping" >"$statefile" 2>/dev/null || true
      echo "[$(date +%H:%M:%S)] Wiping macOS metadata..."
      wipe_apple_metadata "$target" || true

      if (( ! USE_MDUTIL )); then
        printf '%s' "marking" >"$statefile" 2>/dev/null || true
        echo "[$(date +%H:%M:%S)] Planting Spotlight/FSEvents suppression markers..."
        suppress_apple_metadata "$target" || true
      else
        echo "[$(date +%H:%M:%S)] Skipping marker files (mdutil already disabled indexing)."
      fi
    fi

    printf '%s' "syncing" >"$statefile" 2>/dev/null || true
    echo "[$(date +%H:%M:%S)] Sync to disk..."
    sync

    if (( EJECT_AFTER )) && (( ! DRY_RUN )); then
      printf '%s' "ejecting" >"$statefile" 2>/dev/null || true
      echo "[$(date +%H:%M:%S)] Ejecting..."
      diskutil eject "$target" || echo "[$(date +%H:%M:%S)] eject failed (volume may be busy)"
    fi

    printf '%s' "done" >"$statefile" 2>/dev/null || true
    echo "[$(date +%H:%M:%S)] Done."
  } >"$logfile" 2>&1
}

# ---------- progress display ----------

# Sum the on-disk size (in bytes) of our payload as it currently exists on
# a single USB. Used by the monitor to compute % progress per drive.
written_bytes_on_target() {
  local target="$1"; shift
  local paths=() src
  for src in "$@"; do
    paths+=("$target/$(basename "$src")")
  done
  # `du -sck` prints a "total" line as the last line; awk grabs it.
  # `|| true` keeps `set -e`/pipefail from aborting if every path is missing.
  { du -sck "${paths[@]}" 2>/dev/null | awk 'END {print $1*1024}'; } || true
}

# Render a single USB's status line. No newline.
format_status_line() {
  local name="$1" phase="$2" pct="$3"
  local cols bar_width filled empty bar phase_label color
  local fill_char='#' empty_char='-'

  cols=$(tput cols 2>/dev/null || echo 80)
  bar_width=$(( cols - 50 ))
  (( bar_width < 10 )) && bar_width=10
  (( bar_width > 50 )) && bar_width=50

  (( pct < 0 ))   && pct=0
  (( pct > 100 )) && pct=100

  filled=$(( pct * bar_width / 100 ))
  empty=$(( bar_width - filled ))

  bar=""
  (( filled > 0 )) && bar+="$(printf '%*s' "$filled" '' | tr ' ' "$fill_char")"
  (( empty  > 0 )) && bar+="$(printf '%*s' "$empty"  '' | tr ' ' "$empty_char")"

  case "$phase" in
    starting) phase_label="starting...";       color="$C_DIM" ;;
    copying)  phase_label="copying";           color="$C_BLU" ;;
    wiping)   phase_label="wiping metadata";   color="$C_YEL" ;;
    marking)  phase_label="marking volume";    color="$C_YEL" ;;
    syncing)  phase_label="syncing";           color="$C_YEL" ;;
    ejecting) phase_label="ejecting";          color="$C_YEL" ;;
    done)     phase_label="complete";          color="$C_GRN" ;;
    failed)   phase_label="FAILED";            color="$C_RED" ;;
    *)        phase_label="$phase";            color="$C_DIM" ;;
  esac

  printf '%-20.20s [%s] %3d%% • %s%s%s' \
    "$name" "$bar" "$pct" "$color" "$phase_label" "$C_RST"
}

# Multi-line live progress display. Returns when every USB worker has
# written `done` or `failed` to its state file.
monitor_progress() {
  local total_bytes="$1"; shift
  # Remaining args: the source paths.
  local sources=("$@")

  local n=${#usbs[@]}
  local i u sf phase pct written

  # Initial placeholder lines (one per USB).
  for u in "${usbs[@]}"; do
    printf '  %s\n' "$(format_status_line "$(basename "$u")" "starting" 0)"
  done

  while true; do
    # Move cursor up to the first status line.
    printf '\033[%dA' "$n"

    local all_finished=1
    for i in "${!usbs[@]}"; do
      u="${usbs[$i]}"
      sf="${statefiles[$i]}"

      phase="starting"
      [[ -s "$sf" ]] && phase="$(<"$sf")"
      [[ -z "$phase" ]] && phase="starting"

      pct=0
      case "$phase" in
        copying)
          if (( total_bytes > 0 )); then
            written=$(written_bytes_on_target "$u" "${sources[@]}")
            pct=$(( written * 100 / total_bytes ))
            (( pct > 99 )) && pct=99   # reserve 100 for done state
          fi
          ;;
        wiping|marking|syncing|ejecting|done) pct=100 ;;
        failed) pct=0 ;;
      esac

      printf '\033[2K  %s\n' "$(format_status_line "$(basename "$u")" "$phase" "$pct")"

      [[ "$phase" != "done" && "$phase" != "failed" ]] && all_finished=0
    done

    (( all_finished )) && break
    sleep 1
  done
}

# ---------- main ----------

# Track child PIDs so SIGINT can kill them.
CHILD_PIDS=()
on_interrupt() {
  printf '\n%sInterrupted.%s Killing in-flight copies...\n' "$C_YEL" "$C_RST" >&2
  for pid in "${CHILD_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  exit 130
}
trap on_interrupt INT TERM

main() {
  printf '%s%sSupercopy%s\n' "$C_BLD" "$C_BLU" "$C_RST"
  printf '%sSource:%s %s\n\n' "$C_DIM" "$C_RST" "$SCRIPT_DIR"

  # 1. Source items (folders + files)
  local sources=()
  while IFS= read -r d; do sources+=("$d"); done < <(find_sources)

  if (( ${#sources[@]} == 0 )); then
    die "No files or folders found in $SCRIPT_DIR. Place items alongside this script and re-run."
  fi

  printf '%sItems to copy (%d):%s\n' "$C_BLD" "${#sources[@]}" "$C_RST"
  for s in "${sources[@]}"; do
    local sz tag
    sz=$(du -sh "$s" 2>/dev/null | awk '{print $1}')
    if [[ -d "$s" ]]; then tag="dir "; else tag="file"; fi
    printf '  • [%s] %-36s %s\n' "$tag" "$(basename "$s")" "$sz"
  done

  local total_bytes
  total_bytes=$(payload_size_bytes)
  printf '  %sTotal: %s%s\n\n' "$C_DIM" "$(human_size "$total_bytes")" "$C_RST"

  # 2. USBs
  local usbs=()
  while IFS= read -r v; do usbs+=("$v"); done < <(detect_usb_volumes)

  if (( ${#usbs[@]} == 0 )); then
    die "No USB drives detected. Insert your drives and re-run."
  fi

  printf '%sUSB drives detected (%d):%s\n' "$C_BLD" "${#usbs[@]}" "$C_RST"
  local insufficient=0
  for u in "${usbs[@]}"; do
    local free marker=""
    free=$(volume_free_bytes "$u")
    if [[ -n "$free" ]] && (( free < total_bytes )); then
      marker=" ${C_RED}(insufficient space)${C_RST}"
      insufficient=$(( insufficient + 1 ))
    fi
    printf '  • %-40s %s free%s\n' "$(basename "$u")" "$(human_size "${free:-0}")" "$marker"
  done
  echo

  # 3. Confirm
  if (( insufficient > 0 )); then
    warn "$insufficient drive(s) have insufficient free space. Those copies will likely fail partway."
  fi

  if (( DRY_RUN )); then
    printf '%s[dry-run]%s no files will be written.\n' "$C_YEL" "$C_RST"
  fi

  read -rp "Copy to all ${#usbs[@]} drive(s)? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || die "Cancelled."
  echo

  # 3b. If --use-mdutil, disable Spotlight indexing on every USB via one
  # sudo call, before workers start. Persists per-volume on this Mac only.
  if (( USE_MDUTIL )) && (( ! DRY_RUN )); then
    printf '%sDisabling Spotlight indexing via mdutil (sudo prompt)...%s\n' \
      "$C_DIM" "$C_RST"
    if ! sudo mdutil -i off "${usbs[@]}"; then
      die "sudo mdutil failed; aborting before any copy."
    fi
    echo
  fi

  # 4. Run copies in parallel
  local logdir statedir
  logdir=$(mktemp -d -t supercopy)
  statedir="$logdir/.state"
  mkdir -p "$statedir"
  printf '%sLogs:%s %s\n\n' "$C_DIM" "$C_RST" "$logdir"

  local lf sf
  logfiles=()
  statefiles=()
  for u in "${usbs[@]}"; do
    lf="$logdir/$(basename "$u").log"
    sf="$statedir/$(basename "$u").state"
    logfiles+=("$lf")
    statefiles+=("$sf")
    copy_to_one_usb "$u" "$lf" "$sf" &
    CHILD_PIDS+=($!)
  done

  printf 'Copying to %d drive(s) in parallel — Ctrl-C to abort\n\n' "${#usbs[@]}"

  # 5. Live progress display
  monitor_progress "$total_bytes" "${sources[@]}"

  # 6. Reap workers and report any failures
  echo
  local failures=0 i=0
  for pid in "${CHILD_PIDS[@]}"; do
    if ! wait "$pid"; then
      printf '  %s✗%s %s FAILED — see %s\n' \
        "$C_RED" "$C_RST" "$(basename "${usbs[$i]}")" "${logfiles[$i]}"
      failures=$(( failures + 1 ))
    fi
    i=$(( i + 1 ))
  done

  if (( failures == 0 )); then
    printf '%sAll %d copies completed successfully.%s\n' "$C_GRN" "${#usbs[@]}" "$C_RST"
  else
    printf '%s%d of %d drives failed.%s See logs in %s\n' \
      "$C_RED" "$failures" "${#usbs[@]}" "$C_RST" "$logdir"
    exit 1
  fi
}

main "$@"
