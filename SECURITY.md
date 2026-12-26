# Security policy

This utility can remove cache directories and invoke system maintenance commands. Treat unexpected behavior as a data-preservation issue.

- Do not run the utility as root.
- Do not enable passwordless sudo for it.
- Do not run cleanup while applications or build tools are changing the target cache directories.
- Review the complete cleanup plan before confirming.

Until a security contact or private vulnerability-reporting channel is configured, do not publish exploit details or sensitive system information in a public issue. Use a private communication channel with the maintainer.
