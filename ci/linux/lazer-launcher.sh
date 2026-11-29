#!/bin/sh
# Installed-package entry point. The whole Flutter bundle (including libmpv and
# the native audio engine) lives under /opt/lazer, so the launcher only has to
# hand over to the AppRun that AppImage uses as well. Resolve it by absolute
# path: the package must not depend on /opt/lazer being on PATH.
set -eu
exec /opt/lazer/AppRun "$@"
