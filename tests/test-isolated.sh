#!/usr/bin/env bash
# Isolated regression tests for arch-safe-clean. Uses temporary HOME and command shims.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

if (( EUID == 0 )); then
  printf '[ERR] Run this test suite as a regular user, not root.\n' >&2
  exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_SCRIPT="$SCRIPT_DIR/arch-safe-clean.sh"
[[ -f "$SOURCE_SCRIPT" ]] || { printf '[ERR] Missing script: %s\n' "$SOURCE_SCRIPT" >&2; exit 1; }

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/arch-safe-clean-tests.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
TEST_BIN="$TEST_ROOT/bin"
mkdir -p "$TEST_BIN"

# A private copy gets a temporary PATH with test shims ahead of real system tools.
TEST_SCRIPT="$TEST_ROOT/arch-safe-clean-test.sh"
cp -- "$SOURCE_SCRIPT" "$TEST_SCRIPT"
sed "s#^PATH='/usr/bin:/bin'\$#PATH='$TEST_BIN:/usr/bin:/bin'#" "$TEST_SCRIPT" > "$TEST_SCRIPT.new"
mv -- "$TEST_SCRIPT.new" "$TEST_SCRIPT"
chmod 755 "$TEST_SCRIPT"

cat > "$TEST_BIN/sudo" <<'STUB'
#!/usr/bin/env bash
set -eu
printf 'sudo %s\n' "$*" >> "$TEST_LOG"
if [[ "${TEST_SUDO_MODE:-ok}" == 'fail' && ( "${1:-}" == '-n' || "${1:-}" == '-v' ) ]]; then exit 1; fi
if [[ "${1:-}" == '-n' && "${2:-}" == '-v' ]]; then exit 0; fi
if [[ "${1:-}" == '-v' ]]; then exit 0; fi
exec "$@"
STUB

cat > "$TEST_BIN/paccache" <<'STUB'
#!/usr/bin/env bash
set -eu
if [[ "${1:-}" == '-d' ]]; then
  printf 'paccache-dry-run %s\n' "$*" >> "$TEST_LOG"
  [[ "${TEST_PACCACHE_DRYRUN_MODE:-ok}" == 'fail' ]] && exit 2
  if [[ "${TEST_PACCACHE_DRYRUN_MODE:-ok}" == 'unrecognized' ]]; then
    printf 'unexpected future paccache output format\n'
    exit 0
  fi
  candidates="${TEST_PACCACHE_CANDIDATES:-0}"
  if [[ "$candidates" == '0' ]]; then
    printf '==> no candidate packages found for pruning\n'
  else
    printf '==> finished dry run: %s candidates (disk space saved: 12 MiB)\n' "$candidates"
  fi
else
  printf 'paccache-clean %s\n' "$*" >> "$TEST_LOG"
fi
STUB

cat > "$TEST_BIN/journalctl" <<'STUB'
#!/usr/bin/env bash
set -eu
case "${1:-}" in
  --disk-usage)
    [[ "${TEST_JOURNAL_READ_MODE:-ok}" == 'fail' ]] && { printf 'Failed to read journal usage\n' >&2; exit 2; }
    if [[ "${TEST_JOURNAL_READ_MODE:-ok}" == 'unparseable' ]]; then
      printf 'Journal usage is not available in this test fixture.\n'
    else
      printf 'Archived and active journals take up %s in the file system.\n' "${TEST_JOURNAL_USAGE:-1M}"
    fi
    ;;
  --rotate)
    [[ "${2:-}" == --vacuum-size=* ]] || exit 2
    printf 'journal-rotate\n' >> "$TEST_LOG"
    printf 'journal-vacuum %s\n' "$2" >> "$TEST_LOG"
    ;;
  *) exit 2 ;;
esac
STUB

cat > "$TEST_BIN/pacman" <<'STUB'
#!/usr/bin/env bash
# No orphan packages in the test fixture.
exit 1
STUB

cat > "$TEST_BIN/pacman-conf" <<'STUB'
#!/usr/bin/env bash
printf '/var/cache/pacman/pkg\n'
STUB

cat > "$TEST_BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf 'Docker mock: no data.\n'
STUB

cat > "$TEST_BIN/pgrep" <<'STUB'
#!/usr/bin/env bash
set -eu
case "${TEST_PGREP_MODE:-none}" in
  none) exit 1 ;;
  cargo) [[ "${4:-}" == 'cargo' ]] && exit 0 || exit 1 ;;
  browser) [[ "${4:-}" == 'brave' ]] && exit 0 || exit 1 ;;
  error) exit 2 ;;
  *) exit 2 ;;
esac
STUB
cat > "$TEST_BIN/du" <<'STUB'
#!/usr/bin/env bash
set -eu
last_arg="${!#}"
if [[ -n "${TEST_DU_FAIL_PATH:-}" && "$last_arg" == "$TEST_DU_FAIL_PATH" ]]; then
  printf 'du: cannot read directory %s: Permission denied\n' "$last_arg" >&2
  exit 1
fi
exec /usr/bin/du "$@"
STUB
chmod 755 "$TEST_BIN/"*

export TEST_LOG="$TEST_ROOT/actions.log"

new_home() {
  local name="$1"
  TEST_HOME="$TEST_ROOT/$name/home"
  TEST_RUNTIME="$TEST_ROOT/$name/runtime"
  mkdir -p "$TEST_HOME/.cache" "$TEST_RUNTIME"
  chmod 700 "$TEST_RUNTIME"
}

run_test_script() {
  env HOME="$TEST_HOME" XDG_RUNTIME_DIR="$TEST_RUNTIME" \
    TEST_LOG="$TEST_LOG" TEST_PGREP_MODE="${TEST_PGREP_MODE:-none}" \
    TEST_SUDO_MODE="${TEST_SUDO_MODE:-ok}" \
    TEST_PACCACHE_DRYRUN_MODE="${TEST_PACCACHE_DRYRUN_MODE:-ok}" "$TEST_SCRIPT" "$@"
}

# 1. report mode must not create state/lock files.
new_home report
run_test_script report > "$TEST_ROOT/report.out" 2> "$TEST_ROOT/report.err"
[[ ! -e "$TEST_HOME/.local" ]]
[[ ! -e "$TEST_RUNTIME/arch-safe-clean.lock" ]]
grep -q 'mode: report' "$TEST_ROOT/report.out"
grep -q 'does not create a lock file' "$TEST_ROOT/report.out"
printf '[PASS] report mode creates no lock/state file\n'

# 2. Candidate detection is bounded to known cache directories; report does not delete.
mkdir -p "$TEST_HOME/.cache/cargo-probe/target" \
         "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache" \
         "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Code Cache"
printf '[package]\nname="cargo-probe"\nversion="0.1.0"\n' > "$TEST_HOME/.cache/cargo-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/cargo-probe/target/.rustc_info.json"
printf 'generated' > "$TEST_HOME/.cache/cargo-probe/target/build.bin"
printf 'cache' > "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/item.bin"
run_test_script report > "$TEST_ROOT/candidates.out" 2> "$TEST_ROOT/candidates.err"
grep -q 'Cargo target directories inside ~/.cache: 1' "$TEST_ROOT/candidates.out"
grep -q 'Recognized browser cache directories: 2' "$TEST_ROOT/candidates.out"
[[ -f "$TEST_HOME/.cache/cargo-probe/target/build.bin" ]]
[[ -f "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/item.bin" ]]
printf '[PASS] report detects candidates without removing them\n'

# 2a. Symlinked paths are not traversed or treated as cache candidates.
new_home symlink-guard
mkdir -p "$TEST_ROOT/external/project/target" "$TEST_HOME/.cache/linked-project"
printf '[package]\nname="linked-project"\n' > "$TEST_ROOT/external/project/Cargo.toml"
printf '{}' > "$TEST_ROOT/external/project/target/.rustc_info.json"
printf 'must-survive' > "$TEST_ROOT/external/project/target/build.bin"
ln -s "$TEST_ROOT/external/project" "$TEST_HOME/.cache/linked-project/source"
ln -s "$TEST_ROOT/external/project/target" "$TEST_HOME/.cache/linked-project/target"
run_test_script report > "$TEST_ROOT/symlink.out" 2> "$TEST_ROOT/symlink.err"
grep -q 'Cargo target directories inside ~/.cache: 0' "$TEST_ROOT/symlink.out"
[[ -f "$TEST_ROOT/external/project/target/build.bin" ]]
printf '[PASS] symlinked cache paths are not followed or selected\n'

# 3. Leading-zero numeric arguments are interpreted as decimal.
run_test_script report --keep-pacman 08 > "$TEST_ROOT/decimal.out" 2> "$TEST_ROOT/decimal.err"
grep -q 'paccache-dry-run -d -k8' "$TEST_LOG"
if run_test_script report --keep-pacman 11 > /dev/null 2>&1; then
  printf '[FAIL] out-of-range --keep-pacman was accepted\n' >&2
  exit 1
fi
printf '[PASS] decimal option parsing and range validation\n'

# 4. Default cleanup removes only a recognized Cargo target and keeps neighbors.
new_home cargo-clean
mkdir -p "$TEST_HOME/.cache/worker-probe/target"
printf '[package]\nname="worker-probe"\n' > "$TEST_HOME/.cache/worker-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/worker-probe/target/CACHEDIR.TAG"
printf 'build output' > "$TEST_HOME/.cache/worker-probe/target/build.bin"
printf 'source data' > "$TEST_HOME/.cache/worker-probe/source.rs"
: > "$TEST_LOG"
TEST_PGREP_MODE=none run_test_script clean --yes > "$TEST_ROOT/cargo-clean.out" 2> "$TEST_ROOT/cargo-clean.err"
[[ ! -e "$TEST_HOME/.cache/worker-probe/target" ]]
[[ -f "$TEST_HOME/.cache/worker-probe/Cargo.toml" ]]
[[ -f "$TEST_HOME/.cache/worker-probe/source.rs" ]]
! grep -q '^paccache-clean' "$TEST_LOG"
! grep -q '^journal-rotate\|^journal-vacuum' "$TEST_LOG"
grep -q 'Journald: current usage is at or below 200M; rotation and vacuum skipped' "$TEST_ROOT/cargo-clean.out"
! grep -q '^sudo ' "$TEST_LOG"
printf '[PASS] Cargo target is removed while unnecessary Pacman/journald maintenance and sudo are skipped\n'

# 4a. If the Pacman dry run fails, no cleanup action may begin.
new_home dryrun-failure
mkdir -p "$TEST_HOME/.cache/dryrun-probe/target"
printf '[package]\nname="dryrun-probe"\n' > "$TEST_HOME/.cache/dryrun-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/dryrun-probe/target/CACHEDIR.TAG"
printf 'keep' > "$TEST_HOME/.cache/dryrun-probe/target/build.bin"
: > "$TEST_LOG"
if TEST_PACCACHE_DRYRUN_MODE=fail TEST_PGREP_MODE=none run_test_script clean --yes > "$TEST_ROOT/dryrun-failure.out" 2> "$TEST_ROOT/dryrun-failure.err"; then
  printf '[FAIL] cleanup continued despite failed Pacman dry run\n' >&2
  exit 1
fi
[[ -f "$TEST_HOME/.cache/dryrun-probe/target/build.bin" ]]
! grep -q '^paccache-clean\|^journal-rotate\|^journal-vacuum' "$TEST_LOG"
grep -q 'Could not verify the Pacman cache dry-run result' "$TEST_ROOT/dryrun-failure.err"
printf '[PASS] failed Pacman dry run stops cleanup before any change\n'

# 5. A running Cargo process must block Cargo target removal.
new_home cargo-running
mkdir -p "$TEST_HOME/.cache/build/target"
printf '[package]\nname="build"\n' > "$TEST_HOME/.cache/build/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/build/target/.rustc_info.json"
printf 'keep' > "$TEST_HOME/.cache/build/target/build.bin"
TEST_PGREP_MODE=cargo run_test_script clean --yes > "$TEST_ROOT/cargo-running.out" 2> "$TEST_ROOT/cargo-running.err"
[[ -f "$TEST_HOME/.cache/build/target/build.bin" ]]
grep -q 'Cargo-related process is running' "$TEST_ROOT/cargo-running.err"
printf '[PASS] active Cargo process blocks target cleanup\n'

# 6. Browser cleanup is opt-in and still skipped when Brave is running.
new_home browser-running
mkdir -p "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache"
printf 'keep' > "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/item.bin"
TEST_PGREP_MODE=none run_test_script clean --yes > "$TEST_ROOT/browser-default.out" 2> "$TEST_ROOT/browser-default.err"
[[ -f "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/item.bin" ]]
TEST_PGREP_MODE=browser run_test_script clean --yes --browser-cache > "$TEST_ROOT/browser-running.out" 2> "$TEST_ROOT/browser-running.err"
[[ -f "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/item.bin" ]]
grep -q 'A recognized browser is running' "$TEST_ROOT/browser-running.err"
printf '[PASS] browser cleanup is opt-in and blocked while Brave runs\n'

# 6a. Browser cleanup succeeds only for allowlisted cache directories when browsers are closed.
new_home browser-clean
mkdir -p "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache" \
         "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Local Storage"
printf 'cache' > "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache/cache.bin"
printf 'profile-data' > "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Local Storage/leveldb.bin"
TEST_PGREP_MODE=none run_test_script clean --yes --browser-cache > "$TEST_ROOT/browser-clean.out" 2> "$TEST_ROOT/browser-clean.err"
[[ ! -e "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Cache" ]]
[[ -f "$TEST_HOME/.cache/BraveSoftware/Brave-Browser/Default/Local Storage/leveldb.bin" ]]
printf '[PASS] opt-in browser cleanup removes only allowlisted cache; profile data remains\n'

# 7. A failed process check must fail closed.
new_home process-unknown
mkdir -p "$TEST_HOME/.cache/work/target"
printf '[package]\nname="work"\n' > "$TEST_HOME/.cache/work/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/work/target/.rustc_info.json"
printf 'keep' > "$TEST_HOME/.cache/work/target/build.bin"
TEST_PGREP_MODE=error run_test_script clean --yes > "$TEST_ROOT/process-unknown.out" 2> "$TEST_ROOT/process-unknown.err"
[[ -f "$TEST_HOME/.cache/work/target/build.bin" ]]
grep -q 'Could not determine Cargo process state' "$TEST_ROOT/process-unknown.err"
printf '[PASS] unknown process state skips target cleanup\n'

# 7a. An incomplete find scan must never cause partial-candidate cleanup.
new_home incomplete-scan
mkdir -p "$TEST_HOME/.cache/partial/target"
printf '[package]\nname="partial"\n' > "$TEST_HOME/.cache/partial/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/partial/target/.rustc_info.json"
printf 'keep' > "$TEST_HOME/.cache/partial/target/build.bin"
cat > "$TEST_BIN/find" <<'STUB'
#!/usr/bin/env bash
/usr/bin/find "$@"
exit 1
STUB
chmod 755 "$TEST_BIN/find"
if TEST_PGREP_MODE=none run_test_script clean --yes > "$TEST_ROOT/incomplete.out" 2> "$TEST_ROOT/incomplete.err"; then
  printf '[FAIL] cleanup returned success after incomplete scan\n' >&2
  exit 1
else
  scan_status=$?
  [[ "$scan_status" -eq 2 ]]
fi
[[ -f "$TEST_HOME/.cache/partial/target/build.bin" ]]
grep -q 'scan was incomplete' "$TEST_ROOT/incomplete.err"
rm -f -- "$TEST_BIN/find"
printf '[PASS] incomplete find scan fails closed and leaves partial candidates untouched\n'

# 7b. Failed sudo preflight must happen before any cleanup operation starts.
new_home sudo-failure
mkdir -p "$TEST_HOME/.cache/sudo-probe/target"
printf '[package]\nname="sudo-probe"\n' > "$TEST_HOME/.cache/sudo-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/sudo-probe/target/CACHEDIR.TAG"
printf 'keep' > "$TEST_HOME/.cache/sudo-probe/target/build.bin"
: > "$TEST_LOG"
if TEST_SUDO_MODE=fail TEST_PGREP_MODE=none TEST_PACCACHE_CANDIDATES=2 TEST_JOURNAL_USAGE=300M run_test_script clean --yes > "$TEST_ROOT/sudo-failure.out" 2> "$TEST_ROOT/sudo-failure.err"; then
  printf '[FAIL] cleanup continued despite failed sudo preflight\n' >&2
  exit 1
fi
[[ -f "$TEST_HOME/.cache/sudo-probe/target/build.bin" ]]
! grep -q '^paccache-clean\|^journal-rotate\|^journal-vacuum' "$TEST_LOG"
grep -q 'valid cached sudo credentials' "$TEST_ROOT/sudo-failure.err"
printf '[PASS] failed sudo preflight prevents all cleanup actions\n'

# 7c. Journald below or equal to target must not be rotated or vacuumed.
new_home journal-below-target
: > "$TEST_LOG"
TEST_PGREP_MODE=none TEST_JOURNAL_USAGE=129.5M run_test_script clean --yes > "$TEST_ROOT/journal-below.out" 2> "$TEST_ROOT/journal-below.err"
TEST_PGREP_MODE=none TEST_JOURNAL_USAGE=200M run_test_script clean --yes > "$TEST_ROOT/journal-equal.out" 2> "$TEST_ROOT/journal-equal.err"
! grep -q '^journal-rotate\|^journal-vacuum' "$TEST_LOG"
! grep -q '^sudo ' "$TEST_LOG"
grep -q 'current usage is at or below 200M; rotation and vacuum skipped' "$TEST_ROOT/journal-below.out"
grep -q '200M (209715200 bytes); target: 200M (209715200 bytes)' "$TEST_ROOT/journal-equal.out"
printf '[PASS] journald below or exactly at target is not modified and does not request sudo\n'

# 7d. Journald above target is rotated and vacuumed.
new_home journal-above-target
: > "$TEST_LOG"
TEST_PGREP_MODE=none TEST_JOURNAL_USAGE=300M run_test_script clean --yes > "$TEST_ROOT/journal-above.out" 2> "$TEST_ROOT/journal-above.err"
grep -q '^journal-rotate$' "$TEST_LOG"
grep -q '^journal-vacuum --vacuum-size=200M$' "$TEST_LOG"
printf '[PASS] journald above target is vacuumed\n'

# 7e. Unparseable journal usage fails closed before any cleanup operation.
new_home journal-unparseable
mkdir -p "$TEST_HOME/.cache/journal-probe/target"
printf '[package]\nname="journal-probe"\n' > "$TEST_HOME/.cache/journal-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/journal-probe/target/CACHEDIR.TAG"
printf 'keep' > "$TEST_HOME/.cache/journal-probe/target/build.bin"
: > "$TEST_LOG"
if TEST_PGREP_MODE=none TEST_JOURNAL_READ_MODE=unparseable run_test_script clean --yes > "$TEST_ROOT/journal-unparseable.out" 2> "$TEST_ROOT/journal-unparseable.err"; then
  printf '[FAIL] cleanup continued with unparseable journal usage\n' >&2
  exit 1
fi
[[ -f "$TEST_HOME/.cache/journal-probe/target/build.bin" ]]
! grep -q '^paccache-clean\|^journal-rotate\|^journal-vacuum' "$TEST_LOG"
grep -q 'Could not read or parse journald usage' "$TEST_ROOT/journal-unparseable.err"
printf '[PASS] unparseable journal usage stops cleanup before changes\n'

# 7f. Pacman cleanup runs only when the dry run reports candidates.
new_home pacman-candidates
: > "$TEST_LOG"
TEST_PGREP_MODE=none TEST_PACCACHE_CANDIDATES=3 run_test_script clean --yes > "$TEST_ROOT/pacman-candidates.out" 2> "$TEST_ROOT/pacman-candidates.err"
grep -q '^paccache-clean -r -k2$' "$TEST_LOG"
! grep -q '^journal-rotate\|^journal-vacuum' "$TEST_LOG"
printf '[PASS] Pacman pruning runs only when eligible archives are reported\n'

# 7g. Unrecognized paccache output fails closed before any cleanup action.
new_home pacman-unrecognized
mkdir -p "$TEST_HOME/.cache/paccache-probe/target"
printf '[package]\nname="paccache-probe"\n' > "$TEST_HOME/.cache/paccache-probe/Cargo.toml"
printf '{}' > "$TEST_HOME/.cache/paccache-probe/target/CACHEDIR.TAG"
printf 'keep' > "$TEST_HOME/.cache/paccache-probe/target/build.bin"
: > "$TEST_LOG"
if TEST_PGREP_MODE=none TEST_PACCACHE_DRYRUN_MODE=unrecognized run_test_script clean --yes > "$TEST_ROOT/pacman-unrecognized.out" 2> "$TEST_ROOT/pacman-unrecognized.err"; then
  printf '[FAIL] cleanup continued with an unrecognized paccache result\n' >&2
  exit 1
fi
[[ -f "$TEST_HOME/.cache/paccache-probe/target/build.bin" ]]
! grep -q '^paccache-clean\|^journal-rotate\|^journal-vacuum' "$TEST_LOG"
grep -q 'Could not verify the Pacman cache dry-run result' "$TEST_ROOT/pacman-unrecognized.err"
printf '[PASS] unrecognized paccache output stops cleanup before changes\n'

# 7h. Size measurement reports permission failures rather than hiding them as unknown.
new_home du-permission
TEST_DU_FAIL_PATH="$TEST_HOME/.cache" run_test_script report > "$TEST_ROOT/du-permission.out" 2> "$TEST_ROOT/du-permission.err"
grep -q 'unavailable (permission denied).* /tmp/arch-safe-clean-tests' "$TEST_ROOT/du-permission.out"
printf '[PASS] inaccessible directory size is reported explicitly\n'

# 8. Existing lock-file content must survive opening in cleanup mode.
new_home lock
printf 'PRESERVE-THIS-LOCK-CONTENT\n' > "$TEST_RUNTIME/arch-safe-clean.lock"
TEST_PGREP_MODE=none run_test_script clean --yes > "$TEST_ROOT/lock.out" 2> "$TEST_ROOT/lock.err"
grep -q 'PRESERVE-THIS-LOCK-CONTENT' "$TEST_RUNTIME/arch-safe-clean.lock"
printf '[PASS] existing lock file is not truncated\n'

printf '\nAll isolated arch-safe-clean tests passed.\n'
