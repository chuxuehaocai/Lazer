/// The running host as the release pipeline names it.
///
/// `dart:io` and `dart:ffi` answer these questions on desktop and mobile, but
/// neither behaves on the web build, so the two hosts get their own file and
/// this library picks the right one at compile time.
library;

export 'host_platform_io.dart'
    if (dart.library.html) 'host_platform_web.dart';
