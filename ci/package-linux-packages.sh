#!/usr/bin/env bash
# Builds the Debian and RPM packages for one Linux architecture.
#
# Both come from the same Flutter release bundle the AppImage is built from, so
# the three downloads differ only in how they are installed:
#
#   AppImage  one executable file, nothing installed
#   .deb      /opt/lazer + a launcher in /usr/bin        (Debian, Ubuntu, ...)
#   .rpm      the same tree                              (Fedora, openSUSE, ...)
#
# The bundle keeps its own `data/` and `lib/` directories because Flutter
# resolves them next to the real binary, and `lazer-audio` finds FFmpeg through
# `$ORIGIN`. That is also why the launcher is a two-line script instead of a
# symlink: it mirrors the AppImage's AppRun and puts `lib/` on the loader path
# for the libraries the app opens through FFI (libmpv).
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo"

# `--print-versions` answers the format translation below without a Linux
# bundle, which is how ci/tests covers the tag arithmetic on any machine.
print_versions=false
arch=""
for arg in "$@"; do
  case "$arg" in
    --print-versions) print_versions=true ;;
    -*)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
    *) arch=$arg ;;
  esac
done
arch=${arch:-$(uname -m)}

# The tag is what the update checker compares and what users read; branch
# builds get the pubspec version, exactly like BuildInfo does.
raw_version=${LAZER_VERSION:-}
raw_version=${raw_version#v}
raw_version=${raw_version#V}
if [[ ! "$raw_version" =~ ^[0-9]+(\.[0-9]+)*([-.][0-9A-Za-z.-]+)?$ ]]; then
  raw_version=$(awk '/^version:/ { print $2; exit }' pubspec.yaml | cut -d+ -f1)
fi
test -n "$raw_version"

# A Debian version may contain hyphens only when a revision follows, and an RPM
# version may not contain one at all, so the pre-release tag moves into the
# revision there. `2.0.0-beta.2` becomes `2.0.0-beta.2-1` and
# `2.0.0-0.1.beta.2` respectively; both sort below the final `2.0.0`.
deb_version="${raw_version}-1"
if [[ "$raw_version" == *-* ]]; then
  rpm_version=${raw_version%%-*}
  rpm_release="0.1.${raw_version#*-}"
  rpm_release=${rpm_release//-/.}
else
  rpm_version=$raw_version
  rpm_release=1
fi

if [[ "$print_versions" == true ]]; then
  printf 'version=%s\ndeb_version=%s\nrpm_version=%s\nrpm_release=%s\n' \
    "$raw_version" "$deb_version" "$rpm_version" "$rpm_release"
  exit 0
fi

case "$arch" in
  x86_64)
    bundle_arch=x64
    deb_arch=amd64
    rpm_arch=x86_64
    ;;
  aarch64)
    bundle_arch=arm64
    deb_arch=arm64
    rpm_arch=aarch64
    ;;
  *)
    echo "Unsupported architecture: $arch" >&2
    exit 1
    ;;
esac

# Each matrix leg runs on a native runner, so the packages are never
# cross-built: a Debian package built for another architecture would carry the
# wrong binaries without anyone noticing.
test "$(uname -m)" = "$arch" || {
  echo "Refusing to package $arch on $(uname -m)" >&2
  exit 1
}

bundle="build/linux/$bundle_arch/release/bundle"
test -x "$bundle/lazer_nextgen"
test -d "$bundle/data"
test -d "$bundle/lib"
require_file() {
  if [[ ! -f "$1" ]]; then
    echo "Missing required file in the Flutter bundle: $1" >&2
    exit 1
  fi
}
require_file "$bundle/lib/liblazer-audio.so"
require_file "$bundle/lib/liblazer-audio-bridge.so"
for component in avcodec avformat avutil swresample; do
  compgen -G "$bundle/lib/lib${component}.so*" > /dev/null || {
    echo "Missing FFmpeg runtime library in the Flutter bundle: $component" >&2
    exit 1
  }
done

work="$repo/build/linux-packages/$arch"
root="$work/root"
rm -rf -- "$work"
mkdir -p "$root/opt/lazer" \
  "$root/usr/bin" \
  "$root/usr/share/applications" \
  "$root/usr/share/icons/hicolor/256x256/apps" \
  "$repo/dist"

cp -a "$bundle/." "$root/opt/lazer/"
cat > "$root/usr/bin/lazer_nextgen" <<'LAUNCHER'
#!/bin/sh
# Mirrors the AppImage's AppRun: the bundle resolves its own data/ and lib/
# next to the real binary, and FFI-loaded libraries are searched through
# LD_LIBRARY_PATH.
set -eu
APPDIR=${APPDIR:-/opt/lazer}
export LD_LIBRARY_PATH="$APPDIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$APPDIR/lazer_nextgen" "$@"
LAUNCHER
chmod 0755 "$root/usr/bin/lazer_nextgen"
install -m 0644 ci/linux/lazer.desktop \
  "$root/usr/share/applications/lazer.desktop"
install -m 0644 \
  macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png \
  "$root/usr/share/icons/hicolor/256x256/apps/app_icon_256.png"

# Both packages ship the license text the AGPL requires alongside the binary.
mkdir -p "$root/usr/share/doc/lazer"
install -m 0644 LICENSE "$root/usr/share/doc/lazer/LICENSE"
cat > "$root/usr/share/doc/lazer/copyright" <<'COPYRIGHT'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: Lazer
Source: https://github.com/chuxuehaocai/Lazer

Files: *
Copyright: 2026 chuxuehaocai
           2026 Lazer contributors
License: AGPL-3.0-or-later
 The original Lazer source in this repository is licensed under the
 GNU Affero General Public License, version 3 or any later version.
 Components and assets with separate terms are listed in
 THIRD-PARTY-NOTICES.md and retain those terms.
 .
 On Debian systems the full text of the AGPL version 3 is installed at
 /usr/share/common-licenses/AGPL-3.
COPYRIGHT

# media_kit opens libmpv through FFI and the AppImage gets a copy of it from the
# build host through linuxdeploy. The packages carry the same file for the same
# reason: the distro soname differs between releases (libmpv1 / libmpv2), and a
# missing library only shows up as a silent fallback to the system engine.
if ! compgen -G "$root/opt/lazer/lib/libmpv.so*" > /dev/null; then
  system_mpv=$(ldconfig -p | awk '/libmpv\.so\.[12] / && !found { print $NF; found=1 }')
  test -n "$system_mpv" || {
    echo 'No libmpv on the build host; refusing to ship a bundle that cannot load it' >&2
    exit 1
  }
  cp -a "$system_mpv" "$root/opt/lazer/lib/"
  case "$(basename "$system_mpv")" in
    libmpv.so.[12]*) ;;
    *) ln -sfn "$(basename "$system_mpv")" "$root/opt/lazer/lib/libmpv.so.2" ;;
  esac
fi
compgen -G "$root/opt/lazer/lib/libmpv.so*" > /dev/null

# The same exclusion gate the AppImage payload goes through: neither package may
# carry FFmpeg source or license material.
python3 ci/verify-package-contents.py "$root"

installed_size=$(du -sk "$root" | awk '{ print $1 }')

# ---- Debian package ---------------------------------------------------------
#
# `libgtk-3-0` and friends were renamed to `*t64` in the time_t transition, so
# every name that moved is declared with both spellings; the alternatives make
# the package installable on releases on either side of it.
deb_stage="$work/deb"
mkdir -p "$deb_stage"
cp -a "$root/." "$deb_stage/"
mkdir -p "$deb_stage/DEBIAN"
cat > "$deb_stage/DEBIAN/control" <<EOF
Package: lazer
Version: $deb_version
Section: sound
Priority: optional
Architecture: $deb_arch
Installed-Size: $installed_size
Depends: libc6, libstdc++6, libwebkit2gtk-4.1-0, libgtk-3-0 | libgtk-3-0t64, libglib2.0-0 | libglib2.0-0t64, libasound2 | libasound2t64, libpulse0
Recommends: libmpv2 | libmpv1, libayatana-appindicator3-1 | libappindicator3-1
Maintainer: Lazer <lazer@naominet.dev>
Homepage: https://github.com/chuxuehaocai/Lazer
Description: Music player with a native HiFi audio engine
 Lazer plays local files, downloads and streaming catalogues.
 .
 The bundled lazer-audio engine drives WASAPI, ALSA and CoreAudio directly,
 with DSD/DoP output, gapless playback and EQ/limiter processing.
EOF

deb_out="dist/Lazer-Linux-$arch.deb"
rm -f -- "$deb_out"
dpkg-deb --root-owner-group -Zxz --build "$deb_stage" "$deb_out"

# ---- RPM package ------------------------------------------------------------
topdir="$work/rpm"
mkdir -p "$topdir/BUILD" "$topdir/RPMS" "$topdir/SOURCES" "$topdir/SPECS" "$topdir/SRPMS"
mkdir -p "$topdir/SOURCES/tree"
cp -a "$root/." "$topdir/SOURCES/tree/"
cat > "$topdir/SPECS/lazer.spec" <<EOF
%global debug_package %{nil}
# No brp post-processing: the payload is exactly the tree that was verified
# above, and Debian hosts do not ship every brp helper.
%global __os_install_post %{nil}
# The payload is a prebuilt Flutter bundle; automatic dependency generation
# would ask for the private shared objects inside /opt/lazer.
AutoReqProv: no

Name: lazer
Version: $rpm_version
Release: $rpm_release
Summary: Music player with a native HiFi audio engine
License: AGPL-3.0-or-later
URL: https://github.com/chuxuehaocai/Lazer
BuildArch: $rpm_arch
Requires: gtk3
Requires: webkit2gtk4.1
Requires: alsa-lib
Requires: pulseaudio-libs
Recommends: mpv-libs
Recommends: libayatana-appindicator-gtk3

%description
Lazer plays local files, downloads and streaming catalogues.

The bundled lazer-audio engine drives WASAPI, ALSA and CoreAudio directly,
with DSD/DoP output, gapless playback and EQ/limiter processing.

%install
mkdir -p %{buildroot}
cp -a %{_sourcedir}/tree/. %{buildroot}/

%files
/opt/lazer
/usr/bin/lazer_nextgen
/usr/share/applications/lazer.desktop
/usr/share/icons/hicolor/256x256/apps/app_icon_256.png
/usr/share/doc/lazer/copyright
/usr/share/doc/lazer/LICENSE

%changelog
EOF

rpmbuild -bb \
  --define "_topdir $topdir" \
  --define "_binary_payload w2.xzdio" \
  "$topdir/SPECS/lazer.spec"

built=$(find "$topdir/RPMS" -name '*.rpm' -type f -print -quit)
test -n "$built"
rpm_out="dist/Lazer-Linux-$arch.rpm"
rm -f -- "$rpm_out"
cp -f -- "$built" "$rpm_out"

# ---- verify what was actually produced --------------------------------------
expect_path() {
  local listing=$1 path=$2 label=$3
  grep -q -- "$path" <<< "$listing" || {
    echo "$label is missing $path" >&2
    exit 1
  }
}
deb_listing=$(dpkg-deb -c "$deb_out")
rpm_listing=$(rpm -qlp "$rpm_out")
for path in \
  './opt/lazer/lazer_nextgen' \
  './opt/lazer/lib/liblazer-audio.so' \
  './opt/lazer/lib/liblazer-audio-bridge.so' \
  './usr/share/applications/lazer.desktop'; do
  expect_path "$deb_listing" "$path" "$deb_out"
done
for path in \
  '/opt/lazer/lazer_nextgen' \
  '/opt/lazer/lib/liblazer-audio.so' \
  '/opt/lazer/lib/liblazer-audio-bridge.so' \
  '/usr/share/applications/lazer.desktop'; do
  expect_path "$rpm_listing" "$path" "$rpm_out"
done
for component in avcodec avformat avutil swresample; do
  grep -q -- "/opt/lazer/lib/lib${component}\.so" <<< "$deb_listing" || {
    echo "$deb_out carries no $component runtime" >&2
    exit 1
  }
  grep -q -- "/opt/lazer/lib/lib${component}\.so" <<< "$rpm_listing" || {
    echo "$rpm_out carries no $component runtime" >&2
    exit 1
  }
done
grep -q -- '/opt/lazer/lib/libmpv\.so' <<< "$deb_listing" || {
  echo "$deb_out carries no libmpv" >&2
  exit 1
}
grep -q -- '/opt/lazer/lib/libmpv\.so' <<< "$rpm_listing" || {
  echo "$rpm_out carries no libmpv" >&2
  exit 1
}

deb_reported=$(dpkg-deb -f "$deb_out" Architecture)
test "$deb_reported" = "$deb_arch" || {
  echo "$deb_out reports architecture $deb_reported" >&2
  exit 1
}
rpm_reported=$(rpm -qp --qf '%{ARCH}' "$rpm_out")
test "$rpm_reported" = "$rpm_arch" || {
  echo "$rpm_out reports architecture $rpm_reported" >&2
  exit 1
}

(cd dist && sha256sum "$(basename "$deb_out")" > "$(basename "$deb_out").sha256")
(cd dist && sha256sum "$(basename "$rpm_out")" > "$(basename "$rpm_out").sha256")

printf '%s\n' "Built $deb_out ($deb_version, $deb_arch)" "Built $rpm_out ($rpm_version-$rpm_release, $rpm_arch)"
