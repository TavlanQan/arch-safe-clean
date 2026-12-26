# arch-safe-clean

**Version:** 1.1.1  
**Target:** Arch Linux and Arch-based systems with Bash, pacman, and systemd-journald.

A conservative maintenance utility for inspecting disk usage and removing only explicitly allowlisted caches. It is intentionally not a general-purpose `rm` wrapper and does not attempt to decide whether personal files are disposable.

## Operating modes

```bash
arch-safe-clean report
arch-safe-clean clean
```

`report` performs inventory and dry-run checks. It does not create a lock file and does not run cleanup operations. It may read filesystem metadata and invoke read-only queries such as `paccache -d`, `pacman -Qdtq`, `journalctl --disk-usage`, and `docker system df`. Failed size measurements are reported explicitly instead of being silently represented as an ordinary size.

`clean` shows the plan, asks for the exact word `CLEAN`, and only then requests sudo authentication. The utility must be run as the regular user, without `sudo`.

The cleanup lock is created only for `clean`, in the private `$XDG_RUNTIME_DIR` when that directory is owned by the user and has private permissions. Otherwise, it uses `$XDG_STATE_HOME/arch-safe-clean` (default: `~/.local/state/arch-safe-clean`). The lock file is opened in append mode and is never truncated. A newly created empty lock file may remain after a cancelled or completed run.

## What `clean` may change

| Area | Default behavior | Limits |
|---|---|---|
| Pacman package cache | `paccache -r -k2` only when its dry run reports candidates | Keeps two cached versions of installed packages. Does not pass `-u`, does not use `pacman -Scc`, and does not uninstall packages. `paccache` uses the pacman configuration; the report and cleanup plan show configured `CacheDir` entries when `pacman-conf` is available. When no candidates are reported, pruning and sudo authentication are skipped. A failed or unrecognized dry-run result stops cleanup before any change. |
| systemd journal | Rotate, then `journalctl --vacuum-size=200M` only when reported usage exceeds the target | The utility parses `journalctl --disk-usage` and compares its reported total with the configured target. If usage is at or below target, it skips both rotation and vacuum. The target applies to archived journal files, is not a permanent quota, and does not guarantee that total active-plus-archived usage ends below the target. If usage cannot be read or parsed, cleanup stops before any change. |
| Cargo build output | Remove detected `target/` directories inside `~/.cache` | A candidate must have a nearby `Cargo.toml`, a Cargo-generated marker (`.rustc_info.json` or `CACHEDIR.TAG`), be on the same filesystem as `~/.cache`, and contain no symlinked path component. Cargo/rustc process detection must positively report no matching process. If process detection is unavailable or errors, deletion is skipped. |
| Browser cache | Not enabled by default | Enable explicitly with `--browser-cache`. Only recognized `Cache`, `Code Cache`, `GPUCache`, `GrShaderCache`, `DawnCache`, and Firefox `cache2` directories under known browser roots inside `~/.cache` are candidates. A recognized browser must be detected as not running; unknown process state means skip. |

Cargo target directories are considered generated build output, but deleting them means affected projects may need to rebuild. Browser cleanup is optional because some applications keep cache files open or may use names this tool does not recognize. Close browsers before opting in; process detection is an extra safeguard, not a substitute for closing applications.

### Planning behavior in 1.1.1

- Pacman dry-run results are interpreted before cleanup. A recognized “no candidate packages” result causes pruning to be skipped. If `paccache` output changes format or cannot be understood, cleanup fails closed instead of guessing.
- Journald cleanup is skipped when reported usage is at or below the target. The utility does not rotate journals just to discover whether rotation would have made files vacuumable. When usage exceeds the target, it rotates and vacuums archived files. The boundary condition (exactly at target) is tested and skips maintenance.
- A failed `du` measurement is displayed as unavailable, with a permission/error indication; it is not shown as a plausible size. The top-level home inventory still reports inaccessible directories and marks the inventory incomplete.
- If no system-level cleanup is actually required, the utility does not request sudo credentials merely to perform an empty Pacman or journald operation.

## What it deliberately does not remove

- `~/.cache` wholesale, `~/.cargo/registry`, `~/.rustup`, Python `__pycache__`, or npm cache.
- Project source, Git data, databases, application configuration, browser profiles, cookies, passwords, bookmarks, IndexedDB, Local Storage, or service-worker data.
- Personal directories such as downloads, temporary files, games, videos, documents, pictures, music, and project workspaces.
- Application-specific data, databases, game saves, service data, and user backup directories.
- User logs, systemd coredumps, Docker images/containers/volumes/build cache, or orphan packages.

There is no `docker system prune`, `pacman -Rns`, broad `find ... -delete`, `npm cache clean`, Python bytecode deletion, or blanket `rm -rf` against user directories.

## Options

```bash
# Keep only one version of each installed package (less rollback capacity).
arch-safe-clean clean --keep-pacman 1

# Set a different journald vacuum target for archived files.
arch-safe-clean clean --journal-max 500M

# Explicitly include recognized browser cache directories.
arch-safe-clean clean --browser-cache

# Explicitly non-interactive run; valid sudo credentials must already be cached.
sudo -v
arch-safe-clean clean --yes
```

`--keep-pacman` accepts decimal values 1 through 10. The default is 2. Values with leading zeroes (for example `08`) are interpreted as decimal. `--journal-max` accepts values such as `200M`, `500M`, or `1G`; the default is `200M`.

`--yes` never prompts for sudo; when a system-level operation is actually required, valid cached sudo credentials must already exist or the run stops before cleanup. If the plan contains no Pacman or journald changes, sudo is not requested. Do not configure passwordless sudo just for this utility. No systemd timer or automatic schedule is installed.

## Installation

Download and extract the release archive, then install the script into the user's local bin directory:

```bash
cd "$HOME/Downloads"
tar -xzf arch-safe-clean-1.1.1.tar.gz
install -Dm755 "$HOME/Downloads/arch-safe-clean-1.1.1/arch-safe-clean.sh" \
  "$HOME/.local/bin/arch-safe-clean"
```

Run it by its full path until `~/.local/bin` is confirmed to be in `PATH`:

```bash
"$HOME/.local/bin/arch-safe-clean" report
"$HOME/.local/bin/arch-safe-clean" clean
```

## Safety and limitations

- Refuses to run as root; invokes `sudo` only for system-level maintenance.
- Uses a per-user `flock` lock only in cleanup mode. It never truncates an existing lock file.
- Uses NUL-delimited `find` output, quoted paths, and validates every candidate before removal.
- Does not follow symlinked cache roots, candidate directories, or path components; checks that candidates remain below `~/.cache` and on the same filesystem.
- Uses `rm --one-file-system` for allowlisted cache directory removal.
- Rechecks Cargo/browser processes immediately before each candidate removal. Process checks fail closed if `pgrep` is unavailable or returns an unexpected error.
- Uses a restricted system PATH and clears imported shell functions/aliases before calling maintenance tools.
- Stops before cleanup if sudo authentication fails. Reports per-operation failures instead of claiming complete success.
- Process checks are best-effort and cover known process names. Keep applications/build tools closed during cleanup, especially when using `--browser-cache`.
- Like any shell utility operating on a live filesystem, it cannot completely eliminate races with unrelated processes that modify paths at the exact same time. It revalidates paths immediately before deletion, but do not run it while changing cache directory layouts.

## Validation performed for 1.1.1

- `bash -n` for the utility and test suite: passed.
- Included isolated regression suite (`tests/test-isolated.sh`): 19 checks passed using temporary HOME directories and mocked system commands.
- Isolated `report`: verified that it creates no lock/state file.
- Isolated candidate detection: Cargo and Brave cache examples found; `report` left them untouched.
- Decimal argument parsing: `--keep-pacman 08` accepted.
- Isolated cleanup with stubbed `sudo`, `paccache`, `journalctl`, and `pgrep`: only the synthetic Cargo `target/` directory was removed; its manifest and adjacent source file remained.
- Journald below the configured target caused no rotation or vacuum; usage above target triggered the expected mocked operation. Unparseable journal usage stopped cleanup before changes.
- Pacman pruning was invoked only when the dry run reported candidates; no-candidate output skipped both pruning and unnecessary sudo authentication. An unrecognized dry-run output format is also tested to fail closed.
- Permission failures during size measurement were reported explicitly instead of being hidden as `unknown`.
- Browser guard: a simulated running Brave process caused browser cache cleanup to be skipped.
- Lock safety: an existing lock file's contents survived cleanup-mode open.
- Fail-closed process guard: an unexpected `pgrep` error left Cargo output untouched.
- ShellCheck was not available in the build environment.
- On 2026-12-26, `report` was run on one real Arch Linux workstation and completed without performing cleanup. It reported no Pacman candidates with `-k2`, journal usage below the configured target, no Cargo targets under `~/.cache`, and a running Brave process.
- Cleanup mode has **not** been executed on that workstation. Treat the first `clean` run as an explicitly reviewed operation; inspect the full plan before confirming.

## Upstream references

- [Arch Linux `paccache(8)` manual](https://man.archlinux.org/man/paccache.8): dry-run, remove, retention count, configured cache directories, and the `-u` option.
- [systemd `journalctl` manual](https://www.freedesktop.org/software/systemd/man/latest/journalctl.html): journal usage, rotation, and vacuum behavior.

## License

No license has been assigned yet. Until the copyright holder selects and adds a license, all rights are reserved by default. Do not assume permission to redistribute, modify, or incorporate this code into another project.
