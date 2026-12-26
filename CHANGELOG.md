# Changelog

## 1.1.1

- Skip systemd journal rotation and vacuum when reported journal usage is at or below the configured target.
- Parse and compare `journalctl --disk-usage`; fail closed if the command fails or its output cannot be understood.
- Parse `paccache` dry-run results before cleanup. Skip pruning and sudo authentication when no candidate archives are reported; fail closed on errors or unrecognized output.
- Report inaccessible directory sizes explicitly rather than hiding them as `unknown`.
- Avoid requesting sudo credentials when the plan has no system-level changes.
- Extend isolated regression coverage to 19 checks.
