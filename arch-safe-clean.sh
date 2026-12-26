#!/usr/bin/env bash
# arch-safe-clean: conservative Arch Linux maintenance helper.
# Report mode does not create lock files or perform cleanup operations.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077
export LC_ALL=C
# Use system command directories only; do not trust a caller-prepended PATH.
PATH='/usr/bin:/bin'
export PATH
# Remove any shell functions/aliases imported from the environment before using utilities.
while IFS= read -r imported_function; do builtin unset -f "$imported_function"; done < <(builtin compgen -A function)
builtin unalias -a 2>/dev/null || true

readonly VERSION='1.1.1'
readonly DEFAULT_KEEP_PACMAN=2
readonly DEFAULT_JOURNAL_MAX='200M'

COMMAND='report'
KEEP_PACMAN="$DEFAULT_KEEP_PACMAN"
JOURNAL_MAX="$DEFAULT_JOURNAL_MAX"
ASSUME_YES=0
ENABLE_BROWSER_CACHE=0

CARGO_TARGETS=()
BROWSER_CACHES=()
CARGO_SCAN_OK=1
BROWSER_SCAN_OK=1
SUCCEEDED=0
SKIPPED=0
FAILED=0

PACMAN_PLAN_STATE='unchecked'
PACMAN_DRY_RUN_OUTPUT=''
PACMAN_CANDIDATES=0
PACMAN_CLEAN_NEEDED=0
JOURNAL_PLAN_STATE='unchecked'
JOURNAL_USAGE_OUTPUT=''
JOURNAL_USAGE_HUMAN=''
JOURNAL_USAGE_BYTES=0
JOURNAL_TARGET_BYTES=0
JOURNAL_CLEAN_NEEDED=0

info()    { printf '[INFO] %s\n' "$*"; }
warn()    { printf '[WARN] %s\n' "$*" >&2; }
ok()      { printf '[ OK ] %s\n' "$*"; }
error()   { printf '[ERR ] %s\n' "$*" >&2; }
die()     { error "$*"; exit 1; }

usage() {
  cat <<'USAGE'
arch-safe-clean [report|clean] [options]

Commands:
  report                  Read-only audit (default).
  clean                   Show the plan and require typing CLEAN.

Options:
  --yes                   Skip confirmation (clean only; sudo must already be cached).
  --keep-pacman N         Keep N cached versions per installed package (1..10; default: 2).
  --journal-max SIZE      Journald vacuum target, e.g. 200M or 1G (default: 200M).
  --browser-cache         Also remove recognized browser cache directories.
  -h, --help              Show this help.

Default cleanup:
  * paccache: keep two versions per installed package.
  * systemd journal: rotate and vacuum archived files only when reported usage exceeds 200M.
  * Cargo: remove validated Cargo target directories found strictly inside ~/.cache.

Optional browser cleanup:
  * Only recognized cache directories inside known ~/.cache browser roots.
  * Skipped unless --browser-cache is explicitly supplied.
  * Skipped if a recognized browser is running or process detection is unavailable.

Never automatically removed:
  * Python __pycache__, npm cache, ~/.cargo/registry, ~/.rustup.
  * Project source, Git data, application profiles, databases, logs, coredumps.
  * Personal files, project directories, media, downloads, documents, backups,
    databases, or application-specific data.
  * Docker resources or orphan packages.

Examples:
  arch-safe-clean report
  arch-safe-clean clean
  arch-safe-clean clean --keep-pacman 1 --journal-max 500M
  arch-safe-clean clean --browser-cache
  arch-safe-clean clean --yes
USAGE
}

# Parse command only when it is the first argument; options may follow it.
if (($# > 0)); then
  case "$1" in
    report|clean) COMMAND="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) ;;
    *) die "Unknown command: $1" ;;
  esac
fi

while (($# > 0)); do
  case "$1" in
    --yes)
      ASSUME_YES=1
      shift
      ;;
    --keep-pacman)
      (($# >= 2)) || die '--keep-pacman requires a number.'
      [[ "$2" =~ ^[0-9]{1,2}$ ]] || die '--keep-pacman must be a decimal integer from 1 to 10.'
      KEEP_PACMAN=$((10#$2))
      (( KEEP_PACMAN >= 1 && KEEP_PACMAN <= 10 )) || die '--keep-pacman must be between 1 and 10.'
      shift 2
      ;;
    --journal-max)
      (($# >= 2)) || die '--journal-max requires a value such as 200M or 1G.'
      JOURNAL_MAX="${2^^}"
      [[ "$JOURNAL_MAX" =~ ^[1-9][0-9]{0,5}[KMG]$ ]] || die 'Invalid --journal-max value. Use e.g. 200M or 1G.'
      shift 2
      ;;
    --browser-cache)
      ENABLE_BROWSER_CACHE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ "$COMMAND" == 'clean' || "$ASSUME_YES" -eq 0 ]] || die '--yes is valid only with clean.'
[[ "$COMMAND" == 'clean' || "$ENABLE_BROWSER_CACHE" -eq 0 ]] || die '--browser-cache is an option for clean only.'
[[ "$(uname -s)" == 'Linux' ]] || die 'This utility supports Linux only.'
(( EUID != 0 )) || die 'Run this utility as your regular user, without sudo.'
[[ -n "${HOME:-}" && -d "$HOME" ]] || die 'HOME is unset or does not exist.'

readonly USER_ID="$(id -u)"
readonly USER_NAME="$(id -un)"
readonly CACHE_ROOT="$HOME/.cache"
CACHE_REAL=''
if [[ -d "$CACHE_ROOT" && ! -L "$CACHE_ROOT" ]]; then
  if command -v realpath >/dev/null 2>&1; then
    CACHE_REAL="$(realpath -e -- "$CACHE_ROOT")" || CACHE_REAL=''
  fi
fi

require_commands() {
  local missing=() command_name
  for command_name in "$@"; do
    command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
  done
  ((${#missing[@]} == 0)) || die "Missing required command(s): ${missing[*]}"
}

# Read NUL-delimited paths while preserving the exit status of find itself.
# Usage: find_to_array ARRAY_NAME find-arguments...
find_to_array() {
  local -n output_array="$1"
  shift
  local read_fd find_pid find_status
  output_array=()
  exec {read_fd}< <(find "$@" -print0)
  find_pid=$!
  mapfile -d '' -t output_array <&"$read_fd"
  exec {read_fd}<&-
  if wait "$find_pid"; then
    return 0
  else
    find_status=$?
    output_array=()
    return "$find_status"
  fi
}

path_is_inside_cache() {
  local path="$1" resolved cache_device path_device current_cache current component relative
  [[ -n "$CACHE_REAL" && -d "$CACHE_ROOT" && ! -L "$CACHE_ROOT" ]] || return 1
  [[ "$path" == "$CACHE_REAL/"* && -d "$path" && ! -L "$path" ]] || return 1
  current_cache="$(realpath -e -- "$CACHE_ROOT" 2>/dev/null)" || return 1
  [[ "$current_cache" == "$CACHE_REAL" ]] || return 1

  # Reject symlinks in every path component, including names containing newlines.
  relative="${path#"$CACHE_REAL"/}"
  current="$CACHE_REAL"
  while [[ "$relative" == */* ]]; do
    component="${relative%%/*}"
    relative="${relative#*/}"
    [[ -n "$component" ]] || return 1
    current="$current/$component"
    [[ ! -L "$current" ]] || return 1
  done
  [[ -n "$relative" ]] || return 1
  current="$current/$relative"
  [[ ! -L "$current" ]] || return 1

  resolved="$(realpath -e -- "$path" 2>/dev/null)" || return 1
  [[ "$resolved" == "$path" && "$resolved" == "$CACHE_REAL/"* ]] || return 1
  cache_device="$(stat -c '%d' -- "$CACHE_REAL" 2>/dev/null)" || return 1
  path_device="$(stat -c '%d' -- "$resolved" 2>/dev/null)" || return 1
  [[ "$path_device" == "$cache_device" ]]
}

collect_cargo_targets() {
  CARGO_TARGETS=()
  CARGO_SCAN_OK=1
  [[ -n "$CACHE_REAL" ]] || return 0

  local found=() target parent
  if ! find_to_array found "$CACHE_REAL" -xdev -mindepth 2 -maxdepth 7 \
      -type d -name target -prune; then
    CARGO_SCAN_OK=0
    warn 'Could not completely scan ~/.cache for Cargo targets; Cargo cleanup will be skipped.'
    return 1
  fi

  for target in "${found[@]}"; do
    parent="${target%/target}"
    # Cargo.toml plus a Cargo-generated marker limits candidates to build output.
    if [[ -f "$parent/Cargo.toml" && -d "$target" && ! -L "$target" && \
          ( -f "$target/.rustc_info.json" || -f "$target/CACHEDIR.TAG" ) ]] && \
       path_is_inside_cache "$target"; then
      CARGO_TARGETS+=("$target")
    fi
  done
}

collect_browser_caches() {
  BROWSER_CACHES=()
  BROWSER_SCAN_OK=1
  [[ -n "$CACHE_REAL" ]] || return 0

  local roots=(
    "$CACHE_ROOT/BraveSoftware/Brave-Browser"
    "$CACHE_ROOT/chromium"
    "$CACHE_ROOT/google-chrome"
    "$CACHE_ROOT/mozilla/firefox"
    "$CACHE_ROOT/vivaldi"
    "$CACHE_ROOT/opera"
    "$CACHE_ROOT/microsoft-edge"
  )
  local root found=() path
  local -A seen=()

  for root in "${roots[@]}"; do
    [[ -d "$root" && ! -L "$root" ]] || continue
    if ! find_to_array found "$root" -xdev -mindepth 2 -maxdepth 8 -type d \
        \( -name Cache -o -name 'Code Cache' -o -name GPUCache \
           -o -name GrShaderCache -o -name DawnCache -o -name cache2 \) -prune; then
      BROWSER_SCAN_OK=0
      BROWSER_CACHES=()
      warn "Could not completely scan browser cache root: $root; browser cleanup will be skipped."
      return 1
    fi
    for path in "${found[@]}"; do
      if path_is_inside_cache "$path" && [[ -z "${seen[$path]+present}" ]]; then
        BROWSER_CACHES+=("$path")
        seen[$path]=1
      fi
    done
  done
}

# Return values: 0 = a matching process is running; 1 = none found;
# 2 = process state cannot be determined. Unknown means cleanup must be skipped.
process_group_state() {
  local name rc
  command -v pgrep >/dev/null 2>&1 || return 2
  for name in "$@"; do
    if pgrep -u "$USER_ID" -x "$name" >/dev/null 2>&1; then
      return 0
    else
      rc=$?
      (( rc == 1 )) || return 2
    fi
  done
  return 1
}

cargo_process_state() {
  process_group_state cargo rustc rust-analyzer clippy-driver sccache
}

browser_process_state() {
  process_group_state \
    brave brave-bin brave-browser chromium chromium-browser chrome \
    google-chrome google-chrome-stable firefox firefox-esr firefox-bin \
    vivaldi vivaldi-bin opera opera-stable msedge microsoft-edge microsoft-edge-stable
}

state_label() {
  local state="$1"
  case "$state" in
    0) printf 'RUNNING' ;;
    1) printf 'NOT RUNNING' ;;
    *) printf 'UNKNOWN (fail-closed)' ;;
  esac
}

human_size() {
  local path="$1" output status size
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    printf '0 (not present)'
    return 0
  fi
  if output="$(du -sh -- "$path" 2>&1)"; then
    size="$(awk 'NR == 1 {print $1}' <<<"$output")"
    if [[ -n "$size" ]]; then
      printf '%s' "$size"
    else
      printf 'unavailable (du returned no size)'
    fi
    return 0
  else
    status=$?
    if [[ "$output" == *'Permission denied'* ]]; then
      printf 'unavailable (permission denied)'
    else
      printf 'unavailable (du exit %s)' "$status"
    fi
    [[ -z "$output" ]] || warn "Could not measure $path: $output"
    return 0
  fi
}

# Parse the stable C-locale summary emitted by `journalctl --disk-usage`.
# JOURNAL_USAGE_OUTPUT is supplied by the caller; this function performs no I/O.
parse_journal_usage() {
  local output="$1" token bytes
  if [[ "$output" =~ take[[:space:]]+up[[:space:]]+([0-9]+([.][0-9]+)?[BKMG]) ]]; then
    token="${BASH_REMATCH[1]}"
  else
    return 1
  fi

  if [[ "$token" =~ ^([0-9]+)B$ ]]; then
    bytes="${BASH_REMATCH[1]}"
  else
    bytes="$(numfmt --from=iec -- "$token" 2>/dev/null)" || return 1
  fi
  [[ "$bytes" =~ ^[0-9]+$ ]] || return 1
  JOURNAL_USAGE_HUMAN="$token"
  JOURNAL_USAGE_BYTES="$bytes"
  JOURNAL_TARGET_BYTES="$(numfmt --from=iec -- "$JOURNAL_MAX" 2>/dev/null)" || return 1
  [[ "$JOURNAL_TARGET_BYTES" =~ ^[0-9]+$ ]]
}

prepare_journal_plan() {
  JOURNAL_PLAN_STATE='unavailable'
  JOURNAL_CLEAN_NEEDED=0
  JOURNAL_USAGE_OUTPUT=''
  command -v journalctl >/dev/null 2>&1 || return 0

  JOURNAL_PLAN_STATE='error'
  JOURNAL_USAGE_OUTPUT="$(journalctl --disk-usage 2>&1)" || return 1
  if ! parse_journal_usage "$JOURNAL_USAGE_OUTPUT"; then
    JOURNAL_PLAN_STATE='unparseable'
    return 2
  fi

  if (( JOURNAL_USAGE_BYTES > JOURNAL_TARGET_BYTES )); then
    JOURNAL_CLEAN_NEEDED=1
  fi
  JOURNAL_PLAN_STATE='ready'
  return 0
}

prepare_pacman_plan() {
  PACMAN_PLAN_STATE='unavailable'
  PACMAN_CLEAN_NEEDED=0
  PACMAN_CANDIDATES=0
  PACMAN_DRY_RUN_OUTPUT=''
  command -v paccache >/dev/null 2>&1 || return 0

  PACMAN_PLAN_STATE='error'
  PACMAN_DRY_RUN_OUTPUT="$(paccache -d -k"$KEEP_PACMAN" 2>&1)" || return 1

  if [[ "$PACMAN_DRY_RUN_OUTPUT" =~ no[[:space:]]candidate[[:space:]]packages[[:space:]]found[[:space:]]for[[:space:]]pruning ]]; then
    PACMAN_PLAN_STATE='ready'
    return 0
  fi
  if [[ "$PACMAN_DRY_RUN_OUTPUT" =~ finished[[:space:]]dry[[:space:]]run:[[:space:]]([0-9]+)[[:space:]]+candidates ]]; then
    PACMAN_CANDIDATES="${BASH_REMATCH[1]}"
    if (( PACMAN_CANDIDATES > 0 )); then
      PACMAN_CLEAN_NEEDED=1
    fi
    PACMAN_PLAN_STATE='ready'
    return 0
  fi

  PACMAN_PLAN_STATE='unrecognized'
  return 2
}

show_journal_plan() {
  if [[ "$JOURNAL_PLAN_STATE" == 'unavailable' ]]; then
    printf 'Journald cleanup unavailable: journalctl not found.\n'
  elif [[ "$JOURNAL_PLAN_STATE" == 'ready' ]]; then
    printf '%s\n' "$JOURNAL_USAGE_OUTPUT"
    printf 'Current journal usage: %s (%s bytes); target: %s (%s bytes).\n' \
      "$JOURNAL_USAGE_HUMAN" "$JOURNAL_USAGE_BYTES" "$JOURNAL_MAX" "$JOURNAL_TARGET_BYTES"
    if (( JOURNAL_CLEAN_NEEDED == 1 )); then
      printf 'Journald maintenance: required; rotate and vacuum archived files.\n'
    else
      printf 'Journald maintenance: not needed; current usage is at or below target. Rotation and vacuum will be skipped.\n'
    fi
  else
    printf 'Journald plan unavailable: %s.\n' "$JOURNAL_PLAN_STATE"
    [[ -z "$JOURNAL_USAGE_OUTPUT" ]] || printf '%s\n' "$JOURNAL_USAGE_OUTPUT"
  fi
}

show_candidates() {
  local item cargo_state browser_state
  printf '\n===== CACHE CANDIDATES =====\n'
  printf 'Cargo target directories inside ~/.cache: %d\n' "${#CARGO_TARGETS[@]}"
  if [[ "$CARGO_SCAN_OK" -eq 0 ]]; then
    printf '  Scan incomplete: Cargo cleanup disabled.\n'
  else
    for item in "${CARGO_TARGETS[@]}"; do
      printf '  %-8s %s\n' "$(human_size "$item")" "$item"
    done
  fi
  if cargo_process_state; then cargo_state=0; else cargo_state=$?; fi
  printf 'Cargo/rustc process check: %s\n' "$(state_label "$cargo_state")"

  printf '\nRecognized browser cache directories: %d\n' "${#BROWSER_CACHES[@]}"
  if [[ "$BROWSER_SCAN_OK" -eq 0 ]]; then
    printf '  Scan incomplete: browser cleanup disabled.\n'
  else
    for item in "${BROWSER_CACHES[@]}"; do
      printf '  %-8s %s\n' "$(human_size "$item")" "$item"
    done
  fi
  if browser_process_state; then browser_state=0; else browser_state=$?; fi
  printf 'Browser process check: %s\n' "$(state_label "$browser_state")"
  if [[ "$ENABLE_BROWSER_CACHE" -eq 1 ]]; then
    printf 'Browser cleanup: explicitly enabled for this clean run.\n'
  else
    printf 'Browser cleanup: opt-in only; pass --browser-cache to include it in clean.\n'
  fi
}

used_bytes_root() {
  df -B1 --output=used / | awk 'NR == 2 {gsub(/[[:space:]]/, "", $0); print $0}'
}

show_pacman_cache_config() {
  if command -v pacman-conf >/dev/null 2>&1; then
    local configured
    configured="$(pacman-conf CacheDir 2>/dev/null || true)"
    if [[ -n "$configured" ]]; then
      printf 'Configured CacheDir entries (paccache reads pacman configuration):\n%s\n' "$configured"
    else
      printf 'No explicit CacheDir shown; pacman default cache directory applies.\n'
    fi
  else
    printf 'pacman-conf unavailable; paccache will use its own pacman configuration.\n'
  fi
}

report() {
  require_commands df du sort tail awk find realpath stat numfmt
  printf 'arch-safe-clean %s | mode: report (no cleanup operations)\n' "$VERSION"
  printf 'User: %s (UID %s) | Home: %s\n' "$USER_NAME" "$USER_ID" "$HOME"

  printf '\n===== FILESYSTEM =====\n'
  df -hT -- "$HOME" /

  printf '\n===== SELECTED CACHE / SYSTEM DATA =====\n'
  local path
  for path in \
    "$HOME/.cache" "$HOME/.npm" "$HOME/.cargo" "$HOME/.cargo/registry" "$HOME/.rustup" \
    /var/cache/pacman/pkg /var/log/journal /var/lib/systemd/coredump; do
    printf '  %-8s %s\n' "$(human_size "$path")" "$path"
  done

  printf '\n===== PACMAN =====\n'
  show_pacman_cache_config
  if command -v paccache >/dev/null 2>&1; then
    printf 'Dry run, retaining %s versions per installed package (no -u; uninstalled-package archives are not targeted):\n' "$KEEP_PACMAN"
    if prepare_pacman_plan; then
      printf '%s\n' "$PACMAN_DRY_RUN_OUTPUT"
      if (( PACMAN_CLEAN_NEEDED == 1 )); then
        printf 'Pacman cleanup: %s candidate package archives would be eligible.\n' "$PACMAN_CANDIDATES"
      else
        printf 'Pacman cleanup: not needed; no candidate archives were reported.\n'
      fi
    else
      [[ -z "$PACMAN_DRY_RUN_OUTPUT" ]] || printf '%s\n' "$PACMAN_DRY_RUN_OUTPUT"
      warn 'Could not verify the Pacman cache dry-run result; do not run cleanup until this is resolved.'
    fi
  else
    printf 'paccache not found; install pacman-contrib to enable package-cache cleanup.\n'
  fi
  if command -v pacman >/dev/null 2>&1; then
    local orphan_list
    orphan_list="$(pacman -Qdtq 2>/dev/null || true)"
    if [[ -n "$orphan_list" ]]; then
      printf '\nOrphan-package candidates (report only; never auto-removed):\n%s\n' "$orphan_list"
    else
      printf '\nNo orphan packages reported, or pacman could not provide a list.\n'
    fi
  fi

  printf '\n===== SYSTEMD JOURNAL =====\n'
  if command -v journalctl >/dev/null 2>&1; then
    if prepare_journal_plan; then
      show_journal_plan
      printf 'The target applies to archived files only; active journals may keep total usage above the target.\n'
    else
      warn 'Could not read or parse journald usage; an automatic journald cleanup decision cannot be made.'
      show_journal_plan
    fi
  else
    printf 'journalctl not found; journald cleanup unavailable.\n'
  fi

  collect_cargo_targets || true
  collect_browser_caches || true
  show_candidates

  printf '\n===== HOME TOP-LEVEL INVENTORY (READ ONLY) =====\n'
  # Errors remain visible so an inaccessible directory is not mistaken for an empty one.
  du -xhd1 -- "$HOME" | sort -h | tail -n 18 || warn 'Home inventory may be incomplete; review any permission errors above.'

  printf '\n===== DOCKER (REPORT ONLY) =====\n'
  if command -v docker >/dev/null 2>&1; then
    docker system df 2>&1 || warn 'Docker daemon unavailable; no Docker cleanup will be attempted.'
  else
    printf 'Docker not installed.\n'
  fi

  printf '\n===== END OF REPORT =====\n'
  printf 'No cleanup actions were performed. Report mode does not create a lock file.\n'
}

acquire_clean_lock() {
  require_commands flock stat mkdir realpath
  local lock_dir state_home dir_uid dir_mode lock_uid

  lock_dir=''
  if [[ -n "${XDG_RUNTIME_DIR:-}" && -d "$XDG_RUNTIME_DIR" && ! -L "$XDG_RUNTIME_DIR" ]]; then
    dir_uid="$(stat -c '%u' -- "$XDG_RUNTIME_DIR")" || dir_uid=''
    dir_mode="$(stat -c '%a' -- "$XDG_RUNTIME_DIR")" || dir_mode='777'
    if [[ "$dir_uid" == "$USER_ID" ]] && (( (8#$dir_mode & 077) == 0 )); then
      lock_dir="$XDG_RUNTIME_DIR"
    fi
  fi

  if [[ -z "$lock_dir" ]]; then
    state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
    [[ "$state_home" == /* ]] || die 'XDG_STATE_HOME must be an absolute path.'
    lock_dir="$state_home/arch-safe-clean"
    if [[ ! -e "$lock_dir" ]]; then
      mkdir -p -m 700 -- "$lock_dir" || die 'Could not create the private lock directory.'
    fi
    [[ -d "$lock_dir" && ! -L "$lock_dir" ]] || die 'Lock directory is not a real directory.'
    dir_uid="$(stat -c '%u' -- "$lock_dir")" || die 'Could not inspect lock directory owner.'
    dir_mode="$(stat -c '%a' -- "$lock_dir")" || die 'Could not inspect lock directory permissions.'
    [[ "$dir_uid" == "$USER_ID" ]] || die 'Lock directory is not owned by the current user.'
    (( (8#$dir_mode & 077) == 0 )) || die 'Lock directory is accessible by group/others; refusing to use it.'
  fi

  local lock_file="$lock_dir/arch-safe-clean.lock"
  [[ ! -L "$lock_file" ]] || die 'Refusing a symlink lock file.'
  if [[ -e "$lock_file" ]]; then
    [[ -f "$lock_file" ]] || die 'Existing lock path is not a regular file.'
    lock_uid="$(stat -c '%u' -- "$lock_file")" || die 'Could not inspect lock file owner.'
    [[ "$lock_uid" == "$USER_ID" ]] || die 'Lock file is not owned by the current user.'
  fi

  # Append mode is intentional: unlike >, it never truncates an existing file.
  exec 9>>"$lock_file" || die 'Could not open lock file.'
  flock -n 9 || die 'Another arch-safe-clean cleanup is already running.'
}

safe_remove_cache_dir() {
  local path="$1" resolved current_cache cache_device path_device
  if ! path_is_inside_cache "$path"; then
    warn "Refusing unsafe cache path: $path"
    ((SKIPPED += 1))
    return 1
  fi

  # Re-resolve immediately before deletion; never pass the discovered path blindly to rm.
  current_cache="$(realpath -e -- "$CACHE_ROOT" 2>/dev/null)" || current_cache=''
  resolved="$(realpath -e -- "$path" 2>/dev/null)" || resolved=''
  [[ "$current_cache" == "$CACHE_REAL" && "$resolved" == "$CACHE_REAL/"* && -d "$resolved" && ! -L "$path" ]] || {
    warn "Cache path changed during validation; refusing removal: $path"
    ((SKIPPED += 1))
    return 1
  }
  cache_device="$(stat -c '%d' -- "$CACHE_REAL")" || cache_device=''
  path_device="$(stat -c '%d' -- "$resolved")" || path_device=''
  [[ -n "$cache_device" && "$path_device" == "$cache_device" ]] || {
    warn "Cache filesystem boundary changed; refusing removal: $path"
    ((SKIPPED += 1))
    return 1
  }

  if rm -rf --one-file-system -- "$resolved"; then
    ok "Removed cache directory: $path"
    ((SUCCEEDED += 1))
    return 0
  fi
  error "Could not remove cache directory: $path"
  ((FAILED += 1))
  return 1
}

clean() {
  require_commands df du find realpath stat rm awk numfmt
  acquire_clean_lock

  collect_cargo_targets || true
  collect_browser_caches || true

  printf 'arch-safe-clean %s | cleanup plan\n' "$VERSION"
  printf 'Pacman retention: %s versions per installed package.\n' "$KEEP_PACMAN"
  printf 'Cargo target candidates inside ~/.cache: %d (enabled by default).\n' "${#CARGO_TARGETS[@]}"
  if [[ "$ENABLE_BROWSER_CACHE" -eq 1 ]]; then
    printf 'Browser cache candidates: %d (explicitly enabled).\n' "${#BROWSER_CACHES[@]}"
  else
    printf 'Browser cache candidates: %d (not enabled; use --browser-cache to opt in).\n' "${#BROWSER_CACHES[@]}"
  fi
  show_pacman_cache_config

  if command -v paccache >/dev/null 2>&1; then
    prepare_pacman_plan || die 'Could not verify the Pacman cache dry-run result; refusing cleanup before any change.'
    printf '\nPacman dry run (no deletion):\n%s\n' "$PACMAN_DRY_RUN_OUTPUT"
    if (( PACMAN_CLEAN_NEEDED == 1 )); then
      printf 'Pacman cleanup: required (%s candidates).\n' "$PACMAN_CANDIDATES"
    else
      printf 'Pacman cleanup: not needed; no candidate archives.\n'
    fi
  else
    PACMAN_PLAN_STATE='unavailable'
    printf '\nPacman cleanup unavailable: paccache not found.\n'
  fi

  if command -v journalctl >/dev/null 2>&1; then
    prepare_journal_plan || die 'Could not read or parse journald usage; refusing cleanup before any change.'
    printf '\nJournald plan:\n'
    show_journal_plan
  else
    JOURNAL_PLAN_STATE='unavailable'
    printf '\nJournald cleanup unavailable: journalctl not found.\n'
  fi
  show_candidates

  printf '\nProtected: personal files, project sources, databases, application data, backups, browser profiles, Python caches, npm cache, Docker data, orphan packages, user logs, non-journal system logs, and coredumps.\n'
  printf 'Journald archived logs are the explicit system-log exception; only the configured vacuum operation touches them.\n'
  printf 'Only the listed Pacman/journald actions and validated cache directories are eligible.\n'

  if [[ "$ASSUME_YES" -eq 0 ]]; then
    [[ -t 0 ]] || die 'No interactive terminal. Use --yes only after reviewing the plan and arranging valid sudo credentials.'
    printf '\nTo execute the listed actions, type CLEAN: '
    local answer
    IFS= read -r answer
    [[ "$answer" == 'CLEAN' ]] || { info 'Cancelled. No cleanup actions were run.'; return 0; }
  fi

  local needs_sudo=0
  if (( PACMAN_CLEAN_NEEDED == 1 || JOURNAL_CLEAN_NEEDED == 1 )); then
    needs_sudo=1
  fi
  if (( needs_sudo == 1 )); then
    command -v sudo >/dev/null 2>&1 || die 'sudo is required for the selected system maintenance; no cleanup actions were started.'
    if [[ "$ASSUME_YES" -eq 1 ]]; then
      sudo -n -v || die 'Non-interactive mode requires valid cached sudo credentials; no cleanup actions were started.'
    else
      sudo -v || die 'sudo authentication failed; no cleanup actions were started.'
    fi
  fi

  local before_used after_used item process_state
  before_used="$(used_bytes_root 2>/dev/null || printf '0')"
  printf '\n===== EXECUTING CLEANUP =====\n'

  if [[ "$PACMAN_PLAN_STATE" == 'ready' ]]; then
    if (( PACMAN_CLEAN_NEEDED == 1 )); then
      info "Pacman cache: retaining $KEEP_PACMAN versions per installed package."
      if sudo paccache -r -k"$KEEP_PACMAN"; then
        ((SUCCEEDED += 1))
      else
        error 'Pacman cache cleanup failed.'
        ((FAILED += 1))
      fi
    else
      info 'Pacman cache: no eligible archives; pruning skipped.'
      ((SKIPPED += 1))
    fi
  else
    warn 'paccache unavailable; Pacman cleanup skipped.'
    ((SKIPPED += 1))
  fi

  if [[ "$JOURNAL_PLAN_STATE" == 'ready' ]]; then
    if (( JOURNAL_CLEAN_NEEDED == 1 )); then
      info "Journald: usage exceeds target; rotating and vacuuming archived files toward $JOURNAL_MAX."
      if sudo journalctl --rotate --vacuum-size="$JOURNAL_MAX"; then
        ((SUCCEEDED += 1))
      else
        error 'Journald cleanup failed.'
        ((FAILED += 1))
      fi
    else
      info "Journald: current usage is at or below $JOURNAL_MAX; rotation and vacuum skipped."
      ((SKIPPED += 1))
    fi
  else
    warn 'journalctl unavailable; journald cleanup skipped.'
    ((SKIPPED += 1))
  fi

  if [[ "$CARGO_SCAN_OK" -eq 0 ]]; then
    warn 'Cargo scan was incomplete; no Cargo targets were removed.'
    ((FAILED += 1))
  elif ((${#CARGO_TARGETS[@]} > 0)); then
    if cargo_process_state; then process_state=0; else process_state=$?; fi
    if (( process_state == 0 )); then
      warn 'Cargo-related process is running; all Cargo target cleanup was skipped.'
      SKIPPED=$((SKIPPED + ${#CARGO_TARGETS[@]}))
    elif (( process_state == 2 )); then
      warn 'Could not determine Cargo process state; cleanup skipped (fail-closed).'
      SKIPPED=$((SKIPPED + ${#CARGO_TARGETS[@]}))
    else
      for item in "${CARGO_TARGETS[@]}"; do
        if cargo_process_state; then process_state=0; else process_state=$?; fi
        if (( process_state != 1 )); then
          warn 'Cargo process detected or process state unknown; remaining targets skipped.'
          ((SKIPPED += 1))
          break
        fi
        safe_remove_cache_dir "$item" || true
      done
    fi
  fi

  if [[ "$ENABLE_BROWSER_CACHE" -eq 1 ]]; then
    if [[ "$BROWSER_SCAN_OK" -eq 0 ]]; then
      warn 'Browser cache scan was incomplete; no browser caches were removed.'
      ((FAILED += 1))
    elif ((${#BROWSER_CACHES[@]} > 0)); then
      if browser_process_state; then
        process_state=0
      else
        process_state=$?
      fi
      if (( process_state == 0 )); then
        warn 'A recognized browser is running; browser cache cleanup skipped.'
        SKIPPED=$((SKIPPED + ${#BROWSER_CACHES[@]}))
      elif (( process_state == 2 )); then
        warn 'Could not determine browser process state; cleanup skipped (fail-closed).'
        SKIPPED=$((SKIPPED + ${#BROWSER_CACHES[@]}))
      else
        for item in "${BROWSER_CACHES[@]}"; do
          if browser_process_state; then
            process_state=0
          else
            process_state=$?
          fi
          if (( process_state != 1 )); then
            warn 'Browser process detected or process state unknown; remaining caches skipped.'
            ((SKIPPED += 1))
            break
          fi
          safe_remove_cache_dir "$item" || true
        done
      fi
    fi
  fi

  after_used="$(used_bytes_root 2>/dev/null || printf '0')"
  printf '\n===== RESULT =====\n'
  printf 'Successful cleanup operations: %d\n' "$SUCCEEDED"
  printf 'Skipped items/actions:         %d\n' "$SKIPPED"
  printf 'Failed items/actions:          %d\n' "$FAILED"
  if [[ "$before_used" =~ ^[0-9]+$ && "$after_used" =~ ^[0-9]+$ ]]; then
    if (( after_used <= before_used )); then
      numfmt --to=iec-i --suffix=B "$((before_used - after_used))" | awk '{print "Approximate root space reclaimed: " $0}'
    else
      printf 'Root usage increased during cleanup; concurrent system activity may be responsible.\n'
    fi
  else
    printf 'Root-space delta unavailable.\n'
  fi
  df -hT -- /
  printf '\nUser cache now: %s\n' "$(human_size "$HOME/.cache")"
  printf '\nNote: concurrent writes can affect the reported filesystem-space delta.\n'

  [[ "$FAILED" -eq 0 ]] || return 2
}

if [[ "$COMMAND" == 'report' ]]; then
  report
else
  clean
fi
