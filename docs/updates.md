# Update checks

Lazer looks for newer releases on its own GitHub repository. The check is a
single unauthenticated request to the public releases API; there is no account,
no telemetry, and a failure never interrupts playback or startup.

## Where the current version comes from

`lib/diagnostics/build_info.dart` exposes `BuildInfo.version`. Release builds
are stamped by CI with `--dart-define=LAZER_VERSION=<tag>`; local builds fall
back to the version checked into the source. A branch name is not a version, so
it falls back instead of confusing the comparison. `BuildInfo.displayVersion`
adds the `v` the About row shows.

## What counts as newer

`lib/updates/release_version.dart` implements SemVer precedence:

- tags may be written `v2.0.0-beta.2`, `1.5`, or carry a `+build` suffix;
- `2.0.0-beta.2 < 2.0.0-beta.10 < 2.0.0`;
- numeric pre-release identifiers sort below alphanumeric ones.

Drafts and tags that do not parse are ignored. The newest release strictly
greater than the running version wins. A stable build only considers stable
releases; a pre-release build also considers later pre-releases, so beta users
can move from beta 2 to beta 3 while 2.0 users are not pushed onto a beta.

## When it runs

- **Startup.** `AppShell` schedules a check four seconds after the first frame
  when production enables `autoCheckUpdates`. Every process launch checks once,
  regardless of when the previous launch checked. A persisted timestamp is kept
  for diagnostics, but a device clock correction cannot delay the next launch.
- **Client, then plugins.** The client release is checked first. Installed
  plugins are then compared with the configured plugin market one at a time.
  A user with no installed plugins does not make a market request.
- **Retry.** A failed client check retries after five minutes in the same
  session. If the app is backgrounded or another modal is open, the result or
  prompt is retained and presentation is retried every five seconds without
  repeating the network request.
- **Settings → About → 检查更新.** A manual check ignores both the per-launch
  gate and a previous skip.

A check has an 8-second timeout and routes through the same system proxy as the
external charts (`SystemHttpProxy`). Failures are silent on startup and produce
a short snack bar for a manual check.

## Reminding and skipping

A found release opens one dialog with the release name, notes, version pair and
the release page URL:

When another dialog covers the app or it is in the background, the found
release is retained and presentation is retried every five seconds without
another network request.

- **前往下载** opens the page in the system browser. Desktop starts
  `rundll32`/`open`/`xdg-open`; Android and iOS answer a small
  `dev.naominet.lazer/updates` channel. No `url_launcher` dependency is needed.
  When the release carries a package for this host, **立即更新** replaces this
  button and installs inside the app (below).
- **稍后** closes the dialog for this session. The next launch may offer the
  same release again.
- **跳过此版本** persists the normalised version in
  `lazer_skipped_update`. Automatic checks ignore exactly that version; a newer
  release still prompts. The About section shows the skipped version with a
  **恢复提醒** action, so a skip is never a dead end.

The jump from a skipped release to a newer one is intentional: skipping beta 2
does not silence the beta 3 announcement.

## Installing inside the app

A release that publishes a package for this host is installed without a browser:

1. `lib/updates/update_asset.dart` picks the asset for the running platform and
   architecture out of `assets[]`. The names come from
   `.github/workflows/build.yml` (`Lazer-<tag>-Windows-x86_64.zip`,
   `Lazer-<tag>-macOS-arm64.zip`, `Lazer-<tag>-Linux-x86_64.AppImage`,
   `Lazer-<tag>-Android-universal.apk`); the `<asset>.sha256` sidecar is picked
   up as the checksum. An iOS or web build has nothing to install and keeps the
   release-page button.
2. `lib/updates/update_download.dart` streams the archive to
   `Directory.systemTemp/lazer-updates/<asset>` as `<asset>.part`, reporting
   progress, and only renames it once the byte count and SHA-256 agree with the
   release (`digest` from the API, else the sidecar). A cancelled or truncated
   transfer leaves no `.part` behind.
3. `lib/updates/update_install.dart` applies it. Windows and macOS extract into
   a staging directory and start a small detached helper (`apply-update.cmd` /
   `apply-update.sh`) that waits for this PID to exit, copies the bundle over
   the installed one, relaunches it and deletes itself. Linux replaces the
   AppImage named by `$APPIMAGE`; an install from the `.deb`/`.rpm` packages has
   no single file to swap, so that flow stops with the verified archive and its
   path and leaves the package manager as the source of truth. Android hands the
   APK to the platform
   installer through the `FileProvider` declared in the manifest
   (`<applicationId>.updates`, cache path `lazer-updates/`), so the user grants
   "install unknown apps" once instead of leaving the app.
4. `AppState.flushPersistence` runs before the helper starts, so the queue,
   position and settings survive the restart.

`lib/updates/update_flow.dart` owns the whole attempt. The dialog listens to it,
which means closing and reopening the prompt does not restart a download, and a
failure leaves a **重试** button instead of a dead end.

## gh-proxy.com

`assets[]` URLs point at `github.com`, whose asset CDN is routinely unreachable
from mainland China. `lib/updates/gh_proxy.dart` rewrites a download URL to
`https://gh-proxy.com/<original>` and leaves everything else alone — in
particular `api.github.com`, which the mirror does not serve.

The route is on by default and is switched off in
**设置 → 网络代理 → 应用更新**. The choice persists in
`lazer_update_gh_proxy`. The API request keeps using the system proxy described
above; only the archive goes through the mirror, and the checksum sidecar is
fetched the same way as the package it validates.


## Plugin updates

Installed plugins share the same startup pass, with their own per-plugin skip
state in `lazer_skipped_plugin_updates`. The client only offers a market version
that is newer than the installed manifest version, compatible with the current
platform and client version, and not already skipped.

- **稍后** ends the remaining plugin queue for this launch.
- **跳过此版本** skips that exact plugin version and continues with the next
  available plugin.
- **更新** downloads the package, verifies its SHA-256 checksum and manifest,
  installs it atomically, and clears the skip entry for that plugin.

Client and plugin checks are independent. A GitHub failure does not prevent a
plugin market check, and a failed plugin download leaves the installed version
untouched.

## Tests

`test/update_checker_test.dart` covers version parsing and ordering, release
selection for stable and pre-release builds, drafts/malformed tags, HTTP
failures, once-per-launch checks, deferred prompts, automatic retry, and the
skip/manual override. `test/startup_updates_test.dart` covers client and plugin
startup sequencing, compatibility filters, per-version plugin skips, and dialog
deferral. `http.Response` objects are injected, so the suite never touches the
network.

The in-app path has its own unit tests, all offline:
`test/update_asset_test.dart` (per-platform and per-architecture selection,
checksum sidecars, an unlabelled archive, a release with no matching package),
`test/gh_proxy_test.dart` (wrapping, idempotence, the API host left alone,
unwrapping when the switch is off), `test/update_download_test.dart` (hash and
size verification, sidecar fallback, HTTP failure, cancellation, no leftover
`.part`) and `test/update_flow_test.dart` (mirror on/off, flushing state before
the installer runs, a host with no package, a failed download that stays
retryable, the Android hand-off). The downloader and installer are injected, so
no test starts a process, writes over the app, or reaches the network.
