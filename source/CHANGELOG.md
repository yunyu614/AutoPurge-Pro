# Source package notes

Installable module baseline: **AutoPurge Pro v5.1.0 (versionCode 5006)**.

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

v5.0.4 fixes a script-injection vector in the residue list of the WebUI, stores cleanup
results in exclusively created temporary files, enforces package-name whitelist entries
in the native executor, and adds rule-list protection: MT rules that point at user data
directories, rules under whitelisted paths, and blacklist rules that target system
directories or the shared-storage root are removed from the user's lists at upgrade time
and logged to `Clear.log`. See the root `CHANGELOG.md` for details.

v5.0.4-ui redesigns the WebUI: larger type, grouped cards, translucent bars and motion effects
that live in `ui-effects.js`. Cleanup behavior is identical to v5.0.4; the version code is 5005.

v5.1.0 adds tiered cleaning: a one-tap action, a deep tier driven by the rule library in
`engine/rules/deep_paths.conf`, and a special tier for chat media that the user selects per
category. The engine now executes the blacklist and MT lists (`engine_lists=true` by default),
scans private data directories for uninstalled-app leftovers, sizes app caches with a per-app
budget, and reports freed bytes per category. The scheduler script lives in `bin/` and is no
longer executed from shared storage. `bin/MTClear` is an entry script that routes the MT
foreground trigger through the engine; the previous binary is kept as `bin/MTClear.legacy` for
`engine_lists=false`.
