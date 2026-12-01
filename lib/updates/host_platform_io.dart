import 'dart:ffi';
import 'dart:io';

/// `Platform.operatingSystem`: `windows`, `macos`, `linux`, `android` or `ios`.
String hostOperatingSystem() => Platform.operatingSystem;

/// The release-asset spelling of this host's architecture.
///
/// CI names archives after the runner it built on (`x86_64`, `arm64`,
/// `aarch64`) while `Abi.current()` answers in Dart's own spelling
/// (`windows_x64`, `macos_arm64`). This maps between the two.
String hostArchitecture() {
  final String abi;
  try {
    abi = Abi.current().toString();
  } catch (_) {
    return 'x86_64';
  }
  if (abi.endsWith('arm64') || abi.endsWith('aarch64')) return 'arm64';
  if (abi.endsWith('x64') || abi.endsWith('x86_64')) return 'x86_64';
  if (abi.endsWith('ia32') || abi.endsWith('x86')) return 'x86';
  if (abi.endsWith('arm')) return 'arm';
  return 'x86_64';
}
