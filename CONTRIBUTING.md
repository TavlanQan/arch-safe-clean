# Contributing

The project prioritizes data preservation and predictable behavior over maximum disk-space recovery.

## Safety requirements

- Keep `report` read-only: it must not create lock files, state files, or modify caches.
- Never broaden deletion beyond explicit, documented allowlists.
- Never delete personal files, project sources, databases, application profiles, browser profile data, or backup directories.
- Do not run the test suite as root. Tests must use temporary directories and mocked system commands; they must not invoke real cleanup operations through `sudo`.
- Every destructive behavior change must include regression tests for both the intended deletion and nearby data that must survive.
- On uncertainty (unknown command output, inaccessible path, failed process check, incomplete scan), fail closed and explain what was skipped.
- Preserve quoted paths, NUL-delimited path handling, symlink checks, filesystem-boundary checks, and immediate pre-delete validation.
- Do not add a background timer or automatic scheduling without a separate design review and explicit opt-in.

## Validation

Run as an ordinary, unprivileged user:

```bash
bash -n arch-safe-clean.sh
bash -n tests/test-isolated.sh
bash tests/test-isolated.sh
```

If ShellCheck is installed, also run:

```bash
shellcheck arch-safe-clean.sh tests/test-isolated.sh
```

Do not test cleanup against a real home directory or system cache. Use the isolated suite and mocked commands.

## Release process

1. Update the version in `arch-safe-clean.sh`.
2. Add a corresponding section to `CHANGELOG.md`.
3. Update the validation section in `README.md` without claiming checks that were not run.
4. Run all validation commands as a regular user.
5. Regenerate `SHA256SUMS` for the release files and package the release archive.
6. Create an annotated Git tag matching the version, for example `v1.1.2`.
