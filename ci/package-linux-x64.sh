#!/usr/bin/env bash
# Package the linuxdeploy-built AppDir as tar.gz, deb and rpm for x86_64.
#
# The AppDir under build/appimage/<arch>/Lazer.AppDir is produced by
# ci/package-appimage.sh, which linuxdeploy fills while emitting the AppImage.
# That directory is the single verified payload: GTK, libmpv, the native audio
# engine and the FFmpeg runtime are already deployed into it, so every format
# below ships byte-for-byte the same tree the AppImage was built and smoke
# tested from. Reusing it is what keeps deb/rpm free of per-distribution
# dependency mapping (libmpv1 vs libmpv2, the Ubuntu t64 renames, and so on).
#
# ARM64 keeps shipping only an AppImage; this script refuses any other arch.

set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo"

arch=${1:-x86_64}
if [[ "$arch" != x86_64 ]]; then
  echo "deb/rpm/tar.gz are only built for x86_64; ARM64 keeps the AppImage" >&2
  exit 1
fi

appdir="build/appimage/$arch/Lazer.AppDir"
if [[ ! -d "$appdir" ]]; then
  echo "Missing AppDir: $appdir (run ci/package-appimage.sh $arch first)" >&2
  exit 1
fi
if [[ ! -x "$appdir/AppRun" ]]; then
  echo "Missing AppRun in $appdir" >&2
  exit 1
fi

icon_dir="macos/Runner/Assets.xcassets/AppIcon.appiconset"

# A release tag (v2.1.100, v2.0.0-beta.4) wins; branch builds fall back to the
# version in pubspec so the packages still carry a comparable number.
version="${LAZER_VERSION:-}"
version="${version#v}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]]; then
  version="$(sed -n 's/^version:[[:space:]]*//p' pubspec.yaml | head -1 | cut -d+ -f1)"
fi
if [[ -z "$version" ]]; then
  echo "Could not determine a package version" >&2
  exit 1
fi

# Debian sorts "~" below an empty string, so 2.0.0~beta.4 precedes 2.0.0.
deb_version="${version//-/\~}"
# RPM splits the pre-release into Release, leaving Version as the numeric core.
rpm_version="$version"
rpm_release=1
if [[ "$version" == *-* ]]; then
  rpm_version="${version%%-*}"
  rpm_release="0.${version#*-}"
fi

mkdir -p dist
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

echo "Packaging Lazer $version (x86_64) from $appdir"

# --- tar.gz -----------------------------------------------------------------
# Rename the top directory to Lazer/ so extracting creates a self-contained
# folder that runs via ./Lazer/AppRun, exactly like the AppImage's layout.
tarball="$repo/dist/Lazer-Linux-x86_64.tar.gz"
tar -C "$appdir/.." -czf "$tarball" \
  --transform 's,^Lazer\.AppDir,Lazer,' Lazer.AppDir

# --- shared installed payload ----------------------------------------------
# Everything the packages install, assembled once and reused for deb and rpm.
root="$work/root"
mkdir -p "$root/opt"
cp -a "$appdir" "$root/opt/lazer"
install -Dm755 ci/linux/lazer-launcher.sh "$root/usr/bin/lazer"
install -Dm644 ci/linux/lazer-installed.desktop \
  "$root/usr/share/applications/lazer.desktop"
install -Dm644 LICENSE "$root/usr/share/doc/lazer/copyright"
for size in 16 32 64 128 256 512; do
  install -Dm644 "$icon_dir/app_icon_${size}.png" \
    "$root/usr/share/icons/hicolor/${size}x${size}/apps/lazer.png"
done

installed_kb=$(du -sk "$root" | cut -f1)

postinst="$work/postinst"
cat >"$postinst" <<'EOF'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
EOF
postrm="$work/postrm"
cat >"$postrm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
  fi
fi
exit 0
EOF

# --- deb --------------------------------------------------------------------
deb_root="$work/deb"
cp -a "$root" "$deb_root"
mkdir -p "$deb_root/DEBIAN"
install -m755 "$postinst" "$deb_root/DEBIAN/postinst"
install -m755 "$postrm" "$deb_root/DEBIAN/postrm"
cat >"$deb_root/DEBIAN/control" <<EOF
Package: lazer
Version: $deb_version
Section: sound
Priority: optional
Architecture: amd64
Installed-Size: $installed_kb
Depends: libc6
Maintainer: Lazer contributors <noreply@lazer.naominet.dev>
Homepage: https://github.com/chuxuehaocai/Lazer
Description: Lazer music player
 Cross-platform music client with a native HiFi audio engine.
 .
 The package is self-contained: it bundles GTK, libmpv and the FFmpeg
 runtime, so it runs on any distribution with glibc 2.35 or newer.
EOF
dpkg-deb --build --root-owner-group "$deb_root" dist/Lazer-Linux-x86_64.deb

# --- rpm --------------------------------------------------------------------
topdir="$work/rpmbuild"
mkdir -p "$topdir"/{BUILD,RPMS,SOURCES,SPECS,BUILDROOT}
tar -C "$root" -czf "$topdir/SOURCES/payload.tar.gz" .

# List payload files, and only application-private directories, so the RPM
# never claims ownership of /usr/bin, /usr/share or /opt itself. The bundle
# carries symlinks (libmpv.so.2 -> libmpv.so.2.2.0 and the Flutter so chain),
# which rpm must own as links rather than missing from %files. /opt/lazer is
# the one directory outside the file list that the package deliberately owns.
{
  echo '%dir /opt/lazer'
  (cd "$root" && find opt/lazer -mindepth 1 -type d | sed 's|^|%dir /|')
  (cd "$root" && find . \( -type f -o -type l \) | sed 's|^\./|/|')
} >"$work/rpm-files"

spec="$topdir/SPECS/lazer.spec"
cat >"$spec" <<EOF
%global debug_package %{nil}
Name: lazer
Version: $rpm_version
Release: $rpm_release
Summary: Lazer music player
License: AGPL-3.0-or-later
BuildArch: x86_64
Requires: glibc
Source0: payload.tar.gz

%description
Cross-platform music client with a native HiFi audio engine. The package is
self-contained: it bundles GTK, libmpv and the FFmpeg runtime.

%prep
%setup -q -c -T
tar -xzf %{_sourcedir}/payload.tar.gz

%build

%install
mkdir -p %{buildroot}
cp -a . %{buildroot}/

%post
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi

%postun
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi

%files
%defattr(-,root,root,-)
$(cat "$work/rpm-files")
EOF

rpmbuild --define "_topdir $topdir" -bb "$spec" >/dev/null
built_rpm=$(find "$topdir/RPMS" -name '*.rpm' -print -quit)
test -n "$built_rpm" || { echo "rpmbuild produced no package" >&2; exit 1; }
mv "$built_rpm" dist/Lazer-Linux-x86_64.rpm

# --- verification -----------------------------------------------------------
# Read the finished artifacts back, so a package step that dropped the engine
# between the AppDir and the archive cannot reach a release.
required=(
  'AppRun'
  'lazer_nextgen'
  'liblazer-audio.so'
  'liblazer-audio-bridge.so'
)
ffmpeg_components=(avcodec avformat avutil swresample)

check_listing() {
  local label=$1 listing=$2
  for name in "${required[@]}"; do
    grep -q -- "$name" <<<"$listing" || {
      echo "::error::$label carries no $name"
      exit 1
    }
  done
  for component in "${ffmpeg_components[@]}"; do
    grep -q -- "lib${component}\." <<<"$listing" || {
      echo "::error::$label carries no $component runtime library"
      exit 1
    }
  done
  grep -q -- 'libmpv\.so' <<<"$listing" || {
    echo "::error::$label carries no libmpv"
    exit 1
  }
}

check_listing 'the tar.gz' "$(tar -tzf dist/Lazer-Linux-x86_64.tar.gz)"
check_listing 'the deb' "$(dpkg-deb -c dist/Lazer-Linux-x86_64.deb)"
check_listing 'the rpm' "$(rpm -qlp dist/Lazer-Linux-x86_64.rpm)"
grep -q 'usr/bin/lazer' <<<"$(dpkg-deb -c dist/Lazer-Linux-x86_64.deb)"
grep -q '/usr/bin/lazer' <<<"$(rpm -qlp dist/Lazer-Linux-x86_64.rpm)"

for artifact in \
  Lazer-Linux-x86_64.tar.gz \
  Lazer-Linux-x86_64.deb \
  Lazer-Linux-x86_64.rpm; do
  (cd dist && sha256sum "$artifact" >"$artifact.sha256")
done

echo "Built:"
ls -l dist/Lazer-Linux-x86_64.{tar.gz,deb,rpm}
