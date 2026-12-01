import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/updates/release_version.dart';
import 'package:lazer_nextgen/updates/update_asset.dart';
import 'package:lazer_nextgen/updates/update_checker.dart';
import 'package:lazer_nextgen/updates/update_dialog.dart';
import 'package:lazer_nextgen/updates/update_download.dart';
import 'package:lazer_nextgen/updates/update_flow.dart';
import 'package:lazer_nextgen/updates/update_install.dart';

import 'support/music_gateway.dart';

class _FakeDownloader extends UpdateDownloader {
  _FakeDownloader(this.file);

  final File file;
  Uri? lastUrl;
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
    onProgress?.call(const UpdateDownloadProgress(received: 512, total: 2048));
    return UpdateDownloadResult(
      file: file,
      bytes: 2048,
      sha256: 'a' * 64,
      verified: true,
    );
  }
}

class _FakeInstaller extends UpdateInstaller {
  _FakeInstaller(this.outcome);

  final UpdateLaunchOutcome outcome;
  int calls = 0;

  @override
  Future<UpdateLaunchOutcome> apply({
    required File package,
    required UpdateAssetChoice choice,
    required Directory workDirectory,
  }) async {
    calls++;
    return outcome;
  }
}

AppRelease _windowsRelease() => AppRelease(
  tag: 'v2.1.0',
  version: ReleaseVersion.parse('2.1.0')!,
  name: 'Lazer v2.1.0',
  notes: '修好了很多东西',
  url: 'https://github.com/chuxuehaocai/Lazer/releases/tag/v2.1.0',
  prerelease: false,
  assets: <ReleaseAsset>[
    ReleaseAsset(
      name: 'Lazer-v2.1.0-Windows-x86_64.zip',
      url: Uri.parse(
        'https://github.com/chuxuehaocai/Lazer/releases/download/v2.1.0/'
        'Lazer-v2.1.0-Windows-x86_64.zip',
      ),
      size: 2048,
      sha256: 'a' * 64,
    ),
  ],
);

Widget _host(AppState state, AppRelease release) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme(compact: true),
  home: Scaffold(
    body: Builder(
      builder: (BuildContext context) => Center(
        child: TextButton(
          onPressed: () => showUpdateDialog(context, state, release),
          child: const Text('open'),
        ),
      ),
    ),
  ),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('the dialog installs the release without leaving the app', (
    tester,
  ) async {
    final Directory root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('lazer-update-dialog-'),
    ))!;
    final File package = File('${root.path}/pak.zip')
      ..writeAsBytesSync(<int>[1, 2, 3]);
    final _FakeDownloader downloader = _FakeDownloader(package);
    final _FakeInstaller installer = _FakeInstaller(
      UpdateLaunchOutcome.restarting,
    );
    final UpdateFlow flow = UpdateFlow(
      downloader: downloader,
      installer: installer,
      platformOverride: const UpdatePlatform(
        operatingSystem: 'windows',
        architecture: 'x86_64',
      ),
      workDirectoryProvider: () async => root,
    );
    final AppState state = AppState(
      catalog: Catalog(gateway: TestMusicGateway()),
      updateFlow: flow,
    );
    addTearDown(() async {
      state.dispose();
      await root.delete(recursive: true);
    });

    await tester.pumpWidget(_host(state, _windowsRelease()));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('Lazer v2.1.0'), findsOneWidget);
    // The mirror is on by default, so the archive URL is the proxied one.
    expect(find.text('立即更新'), findsOneWidget);
    expect(find.text('前往下载'), findsNothing);

    await tester.tap(find.text('立即更新'));
    for (int frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    // The dialog hands the release to the real flow: the archive is fetched
    // through the mirror, and the next stage is the install (which the widget
    // test cannot reach because flushing playback state needs real I/O).
    expect(downloader.calls, 1);
    expect(downloader.lastUrl!.host, 'gh-proxy.com');
    expect(flow.stage, UpdateStage.installing, reason: 'error: ${flow.error}');
    expect(find.text('正在解压并准备安装…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a release with no package for this host keeps the browser path', (
    tester,
  ) async {
    final AppState state = AppState(
      catalog: Catalog(gateway: TestMusicGateway()),
      updateFlow: UpdateFlow(
        platformOverride: const UpdatePlatform(
          operatingSystem: 'ios',
          architecture: 'arm64',
        ),
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(_host(state, _windowsRelease()));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('前往下载'), findsOneWidget);
    expect(find.text('立即更新'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
