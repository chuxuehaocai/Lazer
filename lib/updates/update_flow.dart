import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'gh_proxy.dart';
import 'update_asset.dart';
import 'update_checker.dart';
import 'update_download.dart';
import 'update_install.dart';

/// Where an in-app update currently is.
enum UpdateStage {
  /// Nothing has been started.
  idle,

  /// Picking the asset and preparing the working directory.
  preparing,

  /// The archive is being transferred.
  downloading,

  /// The archive is complete and is being unpacked.
  installing,

  /// The app is about to be replaced and restarted.
  restarting,

  /// Android's installer now owns the update.
  handedToInstaller,

  /// The package is ready but this build cannot install it itself.
  needsManualStep,

  /// The last attempt failed; [UpdateFlow.error] says why.
  failed,
}

/// Drives one in-app update: select the asset for this host, download it through
/// the configured route, verify it, then hand it to the installer.
///
/// It is a [ChangeNotifier] so the update dialog can render progress without
/// polling, and it keeps the download in one place instead of in the widget so
/// closing and reopening the dialog does not restart it.
class UpdateFlow extends ChangeNotifier {
  UpdateFlow({
    UpdateDownloader? downloader,
    UpdateInstaller? installer,
    this.platformOverride,
    Future<Directory> Function()? workDirectoryProvider,
  }) : _downloader = downloader ?? UpdateDownloader(),
       _installer = installer ?? UpdateInstaller(),
       _workDirectoryProvider = workDirectoryProvider ?? updateWorkDirectory;

  final UpdateDownloader _downloader;
  final UpdateInstaller _installer;

  /// Set by tests to select an asset for a host other than this one.
  final UpdatePlatform? platformOverride;
  final Future<Directory> Function() _workDirectoryProvider;

  UpdateStage _stage = UpdateStage.idle;
  UpdateStage get stage => _stage;

  AppRelease? _release;
  AppRelease? get release => _release;

  UpdateAssetChoice? _choice;
  UpdateAssetChoice? get choice => _choice;

  File? _package;
  File? get package => _package;

  int _received = 0;
  int get received => _received;

  int _total = 0;
  int get total => _total;

  /// 0..1, or null while the size is unknown.
  double? get progress => _total > 0 ? _received / _total : null;

  String? _error;
  String? get error => _error;

  bool _cancelled = false;
  bool _running = false;

  /// Whether an update is in flight (downloading or installing).
  bool get isBusy => _running;

  /// Whether the release has a package this host can install.
  bool get supportsHost =>
      selectUpdateAsset(_release?.assets ?? const <ReleaseAsset>[], _platformOrCurrent) !=
      null;

  /// Whether [release] has a package this host can install.
  ///
  /// The dialog asks this before an attempt starts, so it must not depend on
  /// [release] having been passed to [start] already.
  bool supportsRelease(AppRelease release) =>
      selectUpdateAsset(release.assets, _platformOrCurrent) != null;

  UpdatePlatform get _platformOrCurrent => platformOverride ?? UpdatePlatform.current;

  /// Starts (or restarts) the update for [release].
  ///
  /// [useGhProxy] routes the archive through `gh-proxy.com`, which is what makes
  /// the download usable from mainland China. [beforeInstall] runs once the
  /// package is verified and before the app replaces itself, so the caller can
  /// flush playback state.
  Future<void> start(
    AppRelease release, {
    required bool useGhProxy,
    Future<void> Function()? beforeInstall,
  }) async {
    if (_running) return;
    _running = true;
    _cancelled = false;
    _release = release;
    _error = null;
    _package = null;
    _received = 0;
    _total = 0;
    _stage = UpdateStage.preparing;
    notifyListeners();

    final UpdateAssetChoice? choice = selectUpdateAsset(
      release.assets,
      _platformOrCurrent,
    );
    _choice = choice;
    if (choice == null) {
      _running = false;
      _stage = UpdateStage.needsManualStep;
      notifyListeners();
      return;
    }
    try {
      final Directory work = await _workDirectoryProvider();
      final Uri url = GhProxy.apply(
        choice.asset.url,
        enabled: useGhProxy,
      );
      final Uri? checksumUrl = choice.checksum == null
          ? null
          : GhProxy.apply(choice.checksum!.url, enabled: useGhProxy);
      final File destination = File(
        '${work.path}${Platform.pathSeparator}${_safeName(choice.asset.name)}',
      );
      _stage = UpdateStage.downloading;
      _total = choice.asset.size;
      notifyListeners();
      final UpdateDownloadResult result = await _downloader.download(
        url: url,
        destination: destination,
        expectedSha256: choice.asset.sha256,
        checksumUrl: checksumUrl,
        expectedSize: choice.asset.size,
        isCancelled: () => _cancelled,
        onProgress: (UpdateDownloadProgress progress) {
          _received = progress.received;
          if (progress.total > 0) _total = progress.total;
          notifyListeners();
        },
      );
      _package = result.file;
      if (_cancelled) {
        _running = false;
        _stage = UpdateStage.idle;
        notifyListeners();
        return;
      }
      _stage = UpdateStage.installing;
      notifyListeners();
      await beforeInstall?.call();
      final UpdateLaunchOutcome outcome = await _installer.apply(
        package: result.file,
        choice: choice,
        workDirectory: work,
      );
      _stage = switch (outcome) {
        UpdateLaunchOutcome.restarting => UpdateStage.restarting,
        UpdateLaunchOutcome.handedToInstaller => UpdateStage.handedToInstaller,
        UpdateLaunchOutcome.needsManualStep => UpdateStage.needsManualStep,
      };
    } on UpdateDownloadException catch (error) {
      _stage = UpdateStage.failed;
      _error = error.message;
    } on UpdateInstallException catch (error) {
      _stage = UpdateStage.failed;
      _error = error.message;
    } catch (error) {
      _stage = UpdateStage.failed;
      _error = '更新失败：$error';
    } finally {
      _running = false;
      notifyListeners();
    }
  }

  /// Stops a running download. The partial file is removed by the downloader.
  void cancel() {
    if (!_running) return;
    _cancelled = true;
  }

  /// Clears a finished attempt so the dialog can offer the button again.
  void reset() {
    if (_running) return;
    _stage = UpdateStage.idle;
    _error = null;
    _received = 0;
    _total = 0;
    notifyListeners();
  }

  static String _safeName(String name) {
    final String trimmed = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return trimmed.isEmpty ? 'lazer-update.bin' : trimmed;
  }
}
