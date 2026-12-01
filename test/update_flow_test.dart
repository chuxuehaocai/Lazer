import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/updates/gh_proxy.dart';
import 'package:lazer_nextgen/updates/release_version.dart';
import 'package:lazer_nextgen/updates/update_asset.dart';
import 'package:lazer_nextgen/updates/update_checker.dart';
import 'package:lazer_nextgen/updates/update_download.dart';
import 'package:lazer_nextgen/updates/update_flow.dart';
import 'package:lazer_nextgen/updates/update_install.dart';

class _FakeDownloader extends UpdateDownloader {
  _FakeDownloader({required this.file, this.error});

  final File file;
  final Object? error;
  Uri? lastUrl;
  Uri? lastChecksumUrl;
  String? lastSha256;
  int calls = 0;

  @override
  Future<UpdateDownloadResult> download({
    required Uri url,
    required File destination,
    String? expectedSha256,
    Uri? checksumUrl,
    int expectedSize = 0,
    void Function(UpdateDownloadProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls++;
    lastUrl = url;
    lastChecksumUrl = checksumUrl;
    lastSha256 = expectedSha256;
    onProgress?.call(const UpdateDownloadProgress(received: 4, total: 8));
    final Object? failure = error;
    if (failure != null) throw failure;
    return UpdateDownloadResult(
      file: file,
      bytes: 8,
      sha256: 'a' * 64,
      verified: true,
    );
  }
}

class _FakeInstaller extends UpdateInstaller {
  _FakeInstaller(this.outcome);

  final UpdateLaunchOutcome outcome;
  File? applied;
  UpdateAssetChoice? choice;

  @override
  Future<UpdateLaunchOutcome> apply({
    required File package,
    required UpdateAssetChoice choice,
    required Directory workDirectory,
  }) async {
    applied = package;
    this.choice = choice;
    return outcome;
  }
}

AppRelease _release({bool withAsset = true}) => AppRelease(
  tag: 'v2.1.0',
  version: ReleaseVersion.parse('2.1.0')!,
  name: 'v2.1.0',
  notes: 'notes',
  url: 'https://github.com/chuxuehaocai/Lazer/releases/tag/v2.1.0',
  prerelease: false,
  assets: withAsset
      ? <ReleaseAsset>[
          ReleaseAsset(
            name: 'Lazer-v2.1.0-Windows-x86_64.zip',
            url: Uri.parse(
              'https://github.com/chuxuehaocai/Lazer/releases/download/'
              'v2.1.0/Lazer-v2.1.0-Windows-x86_64.zip',
            ),
            size: 8,
            sha256: 'a' * 64,
          ),
          ReleaseAsset(
            name: 'Lazer-v2.1.0-Windows-x86_64.zip.sha256',
            url: Uri.parse(
              'https://github.com/chuxuehaocai/Lazer/releases/download/'
              'v2.1.0/Lazer-v2.1.0-Windows-x86_64.zip.sha256',
            ),
          ),
        ]
      : const <ReleaseAsset>[],
);

void main() {
  late Directory root;
  late File package;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('lazer-update-flow-');
    package = File('${root.path}/pak.zip')..writeAsBytesSync(<int>[1, 2, 3]);
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  const UpdatePlatform windows = UpdatePlatform(
    operatingSystem: 'windows',
    architecture: 'x86_64',
  );

  test('downloads through the mirror and then installs', () async {
    final _FakeDownloader downloader = _FakeDownloader(file: package);
    final _FakeInstaller installer = _FakeInstaller(
      UpdateLaunchOutcome.restarting,
    );
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: installer,
      platformOverride: windows,
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(_release(), useGhProxy: true);

    expect(downloader.calls, 1);
    expect(downloader.lastUrl!.host, GhProxy.host);
    expect(downloader.lastUrl.toString(), startsWith(GhProxy.prefix));
    expect(downloader.lastChecksumUrl!.host, GhProxy.host);
    expect(downloader.lastSha256, 'a' * 64);
    expect(installer.applied?.path, package.path);
    expect(installer.choice?.kind, UpdatePackageKind.windowsZip);
    expect(flow.stage, UpdateStage.restarting);
    expect(flow.error, isNull);
  });

  test('turning the mirror off restores the direct GitHub URL', () async {
    final _FakeDownloader downloader = _FakeDownloader(file: package);
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: _FakeInstaller(UpdateLaunchOutcome.restarting),
      platformOverride: windows,
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(_release(), useGhProxy: false);

    expect(downloader.lastUrl!.host, 'github.com');
  });

  test('state is flushed before the installer replaces the app', () async {
    final List<String> order = <String>[];
    final _FakeDownloader downloader = _FakeDownloader(file: package);
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: _FakeInstaller(UpdateLaunchOutcome.restarting),
      platformOverride: windows,
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(
      _release(),
      useGhProxy: false,
      beforeInstall: () async => order.add('flush'),
    );
    order.add('installed');

    expect(order, <String>['flush', 'installed']);
  });

  test('a release without a package for this host installs nothing', () async {
    final _FakeDownloader downloader = _FakeDownloader(file: package);
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: _FakeInstaller(UpdateLaunchOutcome.restarting),
      platformOverride: windows,
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(_release(withAsset: false), useGhProxy: true);

    expect(downloader.calls, 0);
    expect(flow.stage, UpdateStage.needsManualStep);
    expect(flow.supportsHost, isFalse);
  });

  test('a failed download reports the reason and stays retryable', () async {
    final _FakeDownloader downloader = _FakeDownloader(
      file: package,
      error: const UpdateDownloadException('下载失败：HTTP 502'),
    );
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: _FakeInstaller(UpdateLaunchOutcome.restarting),
      platformOverride: windows,
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(_release(), useGhProxy: true);

    expect(flow.stage, UpdateStage.failed);
    expect(flow.error, contains('502'));
    flow.reset();
    expect(flow.stage, UpdateStage.idle);
    expect(flow.error, isNull);
  });

  test('Android hands the APK to the platform installer', () async {
    final _FakeInstaller installer = _FakeInstaller(
      UpdateLaunchOutcome.handedToInstaller,
    );
    final UpdateFlow flow = UpdateFlow(
      downloader: _FakeDownloader(file: package),
      installer: installer,
      platformOverride: const UpdatePlatform(
        operatingSystem: 'android',
        architecture: 'arm64',
      ),
      workDirectoryProvider: () async => root,
    );
    addTearDown(flow.dispose);

    await flow.start(
      AppRelease(
        tag: 'v2.1.0',
        version: ReleaseVersion.parse('2.1.0')!,
        name: 'v2.1.0',
        notes: '',
        url: 'https://github.com/chuxuehaocai/Lazer/releases/tag/v2.1.0',
        prerelease: false,
        assets: <ReleaseAsset>[
          ReleaseAsset(
            name: 'Lazer-v2.1.0-Android-universal.apk',
            url: Uri.parse(
              'https://github.com/chuxuehaocai/Lazer/releases/download/'
              'v2.1.0/Lazer-v2.1.0-Android-universal.apk',
            ),
            size: 8,
          ),
        ],
      ),
      useGhProxy: false,
    );

    expect(installer.choice?.kind, UpdatePackageKind.androidApk);
    expect(flow.stage, UpdateStage.handedToInstaller);
  });
}
