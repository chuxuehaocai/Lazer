import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'update_asset.dart';

/// What the app should do now that a package has been prepared.
enum UpdateLaunchOutcome {
  /// A helper process will replace the installed app and start it again; this
  /// process is expected to exit.
  restarting,

  /// The platform installer (Android) now owns the update.
  handedToInstaller,

  /// The package is ready but this build cannot install itself; the caller
  /// should tell the user where the file is.
  needsManualStep,
}

/// An update that could not be staged or started.
class UpdateInstallException implements Exception {
  const UpdateInstallException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Turns a downloaded package into a running new version.
///
/// Desktop builds replace themselves: a small helper script waits for this
/// process to exit, copies the extracted bundle over the installed one and
/// relaunches it. Nothing is written over the live app while it is running, so
/// a failed copy cannot leave a half-updated directory behind a running exe.
class UpdateInstaller {
  UpdateInstaller({
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      ProcessStartMode mode,
    })?
    startProcess,
    void Function(int code)? exitApp,
    Future<bool> Function(String path)? handOffApk,
    Map<String, String>? environment,
    String? resolvedExecutable,
    String? operatingSystem,
  }) : _startProcess = startProcess ?? Process.start,
       _exitApp = exitApp ?? exit,
       _handOffApk = handOffApk ?? _androidInstall,
       _environment = environment ?? Platform.environment,
       _resolvedExecutable = resolvedExecutable ?? Platform.resolvedExecutable,
       _operatingSystem = operatingSystem ?? Platform.operatingSystem;

  final Future<Process> Function(
    String executable,
    List<String> arguments, {
    ProcessStartMode mode,
  })
  _startProcess;
  final void Function(int code) _exitApp;
  final Future<bool> Function(String path) _handOffApk;
  final Map<String, String> _environment;
  final String _resolvedExecutable;
  final String _operatingSystem;

  /// Applies [package], which must already be verified, and returns what the
  /// caller should do.
  Future<UpdateLaunchOutcome> apply({
    required File package,
    required UpdateAssetChoice choice,
    required Directory workDirectory,
  }) async {
    if (!package.existsSync()) {
      throw const UpdateInstallException('更新包不存在');
    }
    final String expected = switch (choice.kind) {
      UpdatePackageKind.windowsZip => 'windows',
      UpdatePackageKind.macosZip => 'macos',
      UpdatePackageKind.appImage => 'linux',
      UpdatePackageKind.androidApk => 'android',
    };
    if (_operatingSystem != expected) {
      throw UpdateInstallException(
        '这个安装包属于 $expected，无法在当前系统上安装',
      );
    }
    switch (choice.kind) {
      case UpdatePackageKind.windowsZip:
        return _applyZip(
          package: package,
          workDirectory: workDirectory,
          executableName: 'lazer_nextgen.exe',
        );
      case UpdatePackageKind.macosZip:
        return _applyMacBundle(package: package, workDirectory: workDirectory);
      case UpdatePackageKind.appImage:
        return _applyAppImage(package: package, workDirectory: workDirectory);
      case UpdatePackageKind.androidApk:
        final bool handed = await _handOffApk(package.path);
        return handed
            ? UpdateLaunchOutcome.handedToInstaller
            : UpdateLaunchOutcome.needsManualStep;
    }
  }

  Future<UpdateLaunchOutcome> _applyZip({
    required File package,
    required Directory workDirectory,
    required String executableName,
  }) async {
    final Directory staging = Directory(p.join(workDirectory.path, 'staging'));
    await _extract(package, staging);
    if (!File(p.join(staging.path, executableName)).existsSync()) {
      throw UpdateInstallException(
        '更新包里没有 $executableName，已放弃安装',
      );
    }
    final Directory installDirectory = Directory(p.dirname(_resolvedExecutable));
    _ensureWritable(installDirectory);
    final File script = File(p.join(workDirectory.path, 'apply-update.cmd'));
    await script.writeAsString(
      _windowsScript(
        staging: staging.path,
        target: installDirectory.path,
        executable: executableName,
        pid: pid,
      ),
    );
    await _startProcess(
      'cmd',
      <String>['/c', script.path],
      mode: ProcessStartMode.detached,
    );
    _exitApp(0);
    return UpdateLaunchOutcome.restarting;
  }

  Future<UpdateLaunchOutcome> _applyMacBundle({
    required File package,
    required Directory workDirectory,
  }) async {
    final Directory staging = Directory(p.join(workDirectory.path, 'staging'));
    await _extract(package, staging);
    final Directory? bundle = _firstBundle(staging);
    if (bundle == null) {
      throw const UpdateInstallException('更新包里没有 .app，已放弃安装');
    }
    // .../Lazer.app/Contents/MacOS/lazer_nextgen -> .../Lazer.app
    final String? target = macBundlePathFor(_resolvedExecutable);
    if (target == null) {
      return UpdateLaunchOutcome.needsManualStep;
    }
    if (p.basename(target) != p.basename(bundle.path)) {
      throw const UpdateInstallException('更新包的 App 名称与已安装的不一致，已放弃安装');
    }
    _ensureWritable(Directory(p.dirname(target)));
    final File script = File(p.join(workDirectory.path, 'apply-update.sh'));
    await script.writeAsString(
      _posixScript(
        lines: <String>[
          r'rm -rf "$TARGET"',
          r'ditto "$STAGED" "$TARGET"',
          r'open "$TARGET"',
        ],
        pid: pid,
        env: <String, String>{'TARGET': target, 'STAGED': bundle.path},
        cleanup: <String>[workDirectory.path],
      ),
    );
    await _chmodExecutable(script);
    await _startProcess(
      '/bin/sh',
      <String>[script.path],
      mode: ProcessStartMode.detached,
    );
    _exitApp(0);
    return UpdateLaunchOutcome.restarting;
  }

  Future<UpdateLaunchOutcome> _applyAppImage({
    required File package,
    required Directory workDirectory,
  }) async {
    final String? appImage = _environment['APPIMAGE']?.trim();
    if (appImage == null || appImage.isEmpty) {
      // Not running from an AppImage (a development bundle, or an unpacked
      // build): there is no single file to replace, so hand the archive over.
      return UpdateLaunchOutcome.needsManualStep;
    }
    final File script = File(p.join(workDirectory.path, 'apply-update.sh'));
    await script.writeAsString(
      _posixScript(
        lines: <String>[
          r'cp -f "$STAGED" "$TARGET"',
          r'chmod +x "$TARGET"',
          r'"$TARGET" &',
        ],
        pid: pid,
        env: <String, String>{'TARGET': appImage, 'STAGED': package.path},
        cleanup: <String>[workDirectory.path],
      ),
    );
    await _chmodExecutable(script);
    await _startProcess(
      '/bin/sh',
      <String>[script.path],
      mode: ProcessStartMode.detached,
    );
    _exitApp(0);
    return UpdateLaunchOutcome.restarting;
  }

  /// Fails before a helper is started when the install location cannot take the
  /// new files.
  ///
  /// Replacing an app in `Program Files` or in `/Applications` needs rights this
  /// process may not have. Discovering that after the app has exited leaves the
  /// user with a restart and no update, so the probe runs first and the dialog
  /// can say why nothing happened.
  void _ensureWritable(Directory target) {
    final File probe = File(
      p.join(target.path, '.lazer-update-probe-${DateTime.now().microsecondsSinceEpoch}'),
    );
    try {
      probe.writeAsStringSync('probe', flush: true);
      probe.deleteSync();
    } on FileSystemException {
      throw UpdateInstallException('没有写入 ${target.path} 的权限，请手动替换更新包');
    }
  }

  Future<void> _extract(File package, Directory staging) async {
    if (staging.existsSync()) await staging.delete(recursive: true);
    await staging.create(recursive: true);
    try {
      final Archive archive = ZipDecoder().decodeStream(
        InputFileStream(package.path),
      );
      extractArchiveToDiskSync(archive, staging.path, throwOnError: true);
    } catch (error) {
      throw UpdateInstallException('解压更新包失败：$error');
    }
  }

  Directory? _firstBundle(Directory root) {
    for (final FileSystemEntity entity in root.listSync()) {
      if (entity is Directory && entity.path.endsWith('.app')) return entity;
    }
    return null;
  }

  Future<void> _chmodExecutable(File script) async {
    try {
      await _startProcess('chmod', <String>['+x', script.path]);
    } catch (_) {
      // A filesystem without POSIX modes still runs `/bin/sh script`.
    }
  }

  String _windowsScript({
    required String staging,
    required String target,
    required String executable,
    required int pid,
  }) {
    return <String>[
      '@echo off',
      'setlocal',
      ':wait',
      'tasklist /FI "PID eq $pid" 2>nul | find "$pid" >nul',
      'if not errorlevel 1 (',
      '  >nul timeout /t 1 /nobreak',
      '  goto wait',
      ')',
      'robocopy "$staging" "$target" /E /R:3 /W:1 /NFL /NDL /NJH /NJS /NP',
      'start "" "$target\\$executable"',
      'rd /s /q "$staging"',
      '(goto) 2>nul & del "%~f0"',
    ].join('\r\n');
  }

  /// A `/bin/sh` helper that waits for this PID to disappear, runs [lines], and
  /// then removes its own staging directory and itself.
  String _posixScript({
    required List<String> lines,
    required int pid,
    required Map<String, String> env,
    required List<String> cleanup,
  }) {
    final StringBuffer buffer = StringBuffer('#!/bin/sh\n');
    env.forEach((String key, String value) {
      buffer.writeln('$key="${_shellEscape(value)}"');
    });
    buffer.writeln('while kill -0 $pid 2>/dev/null; do sleep 1; done');
    for (final String line in lines) {
      buffer.writeln(line);
    }
    for (final String path in cleanup) {
      buffer.writeln('rm -rf "${_shellEscape(path)}"');
    }
    buffer.writeln(r'rm -f "$0"');
    return buffer.toString();
  }

  static String _shellEscape(String value) =>
      value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');

  static Future<bool> _androidInstall(String path) async {
    try {
      return await const MethodChannel(
            'dev.naominet.lazer/updates',
          ).invokeMethod<bool>('installApk', <String, Object>{
            'path': path,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }
}

/// The `.app` bundle that contains [executable], or null when the binary is
/// not inside one.
///
/// A macOS bundle is `Lazer.app/Contents/MacOS/lazer_nextgen`, so the bundle is
/// three directories up from the binary. Returning null (rather than a guess)
/// keeps a development launcher outside a bundle from having its directory
/// copied over.
String? macBundlePathFor(String executable) {
  // macOS paths are POSIX whatever host is doing the arithmetic, so this uses
  // the posix context instead of the platform default.
  final String bundle = p.posix.normalize(
    p.posix.join(p.posix.dirname(executable), '..', '..'),
  );
  return bundle.endsWith('.app') ? bundle : null;
}

/// The working directory release downloads and staging live in.
///
/// It is created lazily and reused across attempts so a retry does not pile up
/// temporary archives.
Future<Directory> updateWorkDirectory() async {
  final Directory directory = Directory(
    p.join(Directory.systemTemp.path, 'lazer-updates'),
  );
  if (!directory.existsSync()) await directory.create(recursive: true);
  return directory;
}

/// Deletes staged downloads older than [olderThan] so a failed attempt cannot
/// hold disk space forever. Called once per launch; cleanup is best effort.
Future<void> pruneStaleUpdateDownloads({
  Duration olderThan = const Duration(days: 7),
}) async {
  try {
    await pruneUpdateWorkDirectory(await updateWorkDirectory(), olderThan: olderThan);
  } catch (error) {
    // A missing or read-only cache directory must not affect startup.
    debugPrint('update cleanup skipped: $error');
  }
}

/// Deletes staged downloads older than [olderThan] so a failed attempt cannot
/// hold disk space forever.
Future<void> pruneUpdateWorkDirectory(
  Directory directory, {
  Duration olderThan = const Duration(days: 7),
}) async {
  final DateTime cutoff = DateTime.now().subtract(olderThan);
  try {
    for (final FileSystemEntity entity in directory.listSync()) {
      final DateTime modified = entity.statSync().modified;
      if (modified.isAfter(cutoff)) continue;
      if (entity is Directory) {
        await entity.delete(recursive: true);
      } else {
        await entity.delete();
      }
    }
  } catch (_) {
    // Cleanup is best effort; a locked file is retried next launch.
  }
}
