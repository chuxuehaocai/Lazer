# Linux deb, rpm and tar.gz packages

The Linux x86_64 build now produces four artifacts from one payload instead of
only an AppImage. This document records the design and the reasons behind it.

## What ships

| Artifact | Format | Installs to |
| --- | --- | --- |
| `Lazer-Linux-x86_64.AppImage` | single file | nothing; runs in place |
| `Lazer-Linux-x86_64.tar.gz` | portable archive | nothing; extract and run `./Lazer/AppRun` |
| `Lazer-Linux-x86_64.deb` | Debian/Ubuntu package | `/opt/lazer`, launcher `/usr/bin/lazer` |
| `Lazer-Linux-x86_64.rpm` | Fedora/RHEL/openSUSE package | `/opt/lazer`, launcher `/usr/bin/lazer` |

ARM64 keeps shipping only an AppImage: `ci/package-linux-x64.sh` refuses any
other architecture, and the workflow only invokes it for `x86_64`.

## One payload, four formats

`ci/package-appimage.sh` runs `linuxdeploy`, which fills
`build/appimage/x86_64/Lazer.AppDir` while it emits the AppImage. That directory
already contains GTK, glib/gdk-pixbuf loaders, libmpv, the native audio engine
and the FFmpeg runtime, because linuxdeploy resolves them as part of building
the AppImage.

`ci/package-linux-x64.sh` consumes that same AppDir, so the deb, the rpm and
the tar.gz carry the exact tree the AppImage was smoke tested from. There is no
second dependency resolution step that could disagree with the AppImage.

### Why not declare `Depends: libmpv2`

`package:media_kit` loads libmpv from the system path
(`libmpv.so` → `libmpv.so.2` → `libmpv.so.1`), so declaring a dependency would
technically work. In practice the package name differ per distribution:

- Debian 12: `libmpv1`; Debian 13 / Ubuntu 24.04+: `libmpv2`
- Fedora / RHEL: `mpv-libs`
- Ubuntu 24.04 renamed GTK and ALSA to `libgtk-3-0t64`, `libasound2t64`, so a
  single `Depends:` line cannot cover both old and new releases.

Bundling the libraries keeps the packages installable on any distribution with
glibc 2.35 or newer, and matches what the AppImage already does. The trade-off
is size: the packages are around 100 MB, which is expected for a player that
ships FFmpeg.

## Install layout

The whole payload goes to `/opt/lazer`; `/usr/bin/lazer` is a two-line shim:

```sh
exec /opt/lazer/AppRun "$@"
```

`AppRun` locates its own directory, so the shim must use an absolute path rather
than rely on `/opt/lazer` being on `PATH`. The desktop entry
(`ci/linux/lazer-installed.desktop`) uses `Exec=lazer`, `Icon=lazer` and
`StartupWMClass=dev.naominet.lazer`, and the icons are installed into
`hicolor/{16,32,64,128,256,512}`. `postinst`/`postrm` refresh the desktop
database and the icon cache when those tools are present.

Uninstalling removes `/opt/lazer`, `/usr/bin/lazer`, the desktop entry and the
icons, so nothing is left behind.

## Version mapping

| Tag | deb `Version:` | rpm `Version:` / `Release:` |
| --- | --- | --- |
| `v2.1.100` | `2.1.100` | `2.1.100` / `1` |
| `v2.0.0-beta.4` | `2.0.0~beta.4` | `2.0.0` / `0.beta.4` |

Debian sorts `~` below the empty string, so `2.0.0~beta.4` precedes `2.0.0`.
RPM splits the pre-release into `Release`, leaving `Version` numeric.

## Verification

`ci/package-linux-x64.sh` reads every finished artifact back and fails the build
if the tar.gz, the deb or the rpm is missing any of:

- `AppRun` and `lazer_nextgen`
- `liblazer-audio.so` and `liblazer-audio-bridge.so`
- `libavcodec`, `libavformat`, `libavutil`, `libswresample`
- `libmpv.so`

The Linux workflow then installs the deb for real, starts `lazer` under Xvfb and
a session bus, and removes the package again, so the `/opt/lazer` +
`/usr/bin/lazer` shim is exercised rather than only the extracted AppDir. The
release job additionally requires the tar.gz and the deb to carry the same
native engine files.

## Release notes

`.github/release_template.md` owns the download table with clickable badges;
`ci/render-release-notes.py` fills it in and injects the hand-written
`docs/releases/<tag>.md` body, stopping before that file's own Downloads section
so the table is not duplicated.
