# Source package notes

The installable module is built from this directory. The authoritative project overview and user-facing feature description live in the repository-root README.md and MODULE_DESCRIPTION.md.

Current baseline: AutoPurge Pro v5.0.1-dev (versionCode 5001).

- Shell control and scheduling: bin/
- Native scanner source and runtime binary: engine/
- Web interface: webroot/
- Installer and lifecycle scripts: install.sh, service.sh, uninstall.sh
- Module metadata: module.prop

The native scanner is rebuilt from autopurge_scan.c by CI with the pinned Android NDK. Do not remove runtime binaries or libraries merely because they are compiled artifacts: some are required by the installed module. Historical ZIPs are not source dependencies and are kept out of this directory.
