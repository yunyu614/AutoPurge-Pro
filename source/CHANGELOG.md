# Source package notes

Installable module baseline: **AutoPurge Pro v5.0.3 (versionCode 5003)**.

- Module identity: `Clear_Rubbish`
- Shell control, scheduled tasks and compatibility workers: `bin/`
- Native scanner source and ARM64 runtime binary: `engine/`
- Web interface: `webroot/`
- Installer and lifecycle scripts: `install.sh`, `service.sh`, `uninstall.sh`
- Module metadata: `module.prop`

The scheduled APK cleanup option is part of this baseline. It is controlled by `apk_cleaning` and limited to the configured shared-storage download directory. Do not remove its installer, configuration, UI or worker path.

The native scanner binary is rebuilt from `autopurge_scan.c` by CI with the pinned Android NDK. Do not remove runtime binaries or libraries merely because they are compiled artifacts: some are required by the installed module. Historical ZIP archives are not source dependencies and are kept out of the repository root.

v5.0.2 adds MT rule migration/filtering so legacy `MT.conf` entries cannot delete
`/data/media/0/.transforms` or broad hidden files under Downloads/Pictures.

v5.0.3 adds the PolyForm Noncommercial License 1.0.0 (`LICENSE`) and updates the
bundled copyright/license notice; cleanup behavior is unchanged.
