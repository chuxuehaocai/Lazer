import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/updates/update_asset.dart';
import 'package:lazer_nextgen/updates/update_checker.dart';

ReleaseAsset _asset(String name, {String? sha256}) => ReleaseAsset(
  name: name,
  url: Uri.parse(
    'https://github.com/chuxuehaocai/Lazer/releases/download/v2.1.0/$name',
  ),
  size: 1024,
  sha256: sha256,
);

/// The asset set `.github/workflows/build.yml` stages for a tag build.
List<ReleaseAsset> _releaseAssets() {
  const String tag = 'v2.1.0';
  return <ReleaseAsset>[
    _asset('Lazer-$tag-Windows-x86_64.zip', sha256: 'a' * 64),
    _asset('Lazer-$tag-Windows-x86_64.zip.sha256'),
    _asset('Lazer-$tag-macOS-arm64.zip'),
    _asset('Lazer-$tag-macOS-arm64.zip.sha256'),
    _asset('Lazer-$tag-macOS-x86_64.zip'),
    _asset('Lazer-$tag-Linux-x86_64.AppImage'),
    _asset('Lazer-$tag-Linux-x86_64.AppImage.sha256'),
    _asset('Lazer-$tag-Linux-aarch64.AppImage'),
    _asset('Lazer-$tag-Android-universal.apk'),
    _asset('Lazer-$tag-Android-universal.apk.sha256'),
    _asset('Lazer-$tag-iOS-aarch64.ipa'),
  ];
}

void main() {
  test('Windows picks its own archive and carries the checksum', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      _releaseAssets(),
      const UpdatePlatform(operatingSystem: 'windows', architecture: 'x86_64'),
    );
    expect(choice, isNotNull);
    expect(choice!.asset.name, 'Lazer-v2.1.0-Windows-x86_64.zip');
    expect(choice.kind, UpdatePackageKind.windowsZip);
    expect(choice.checksum?.name, 'Lazer-v2.1.0-Windows-x86_64.zip.sha256');
    expect(choice.asset.sha256, 'a' * 64);
  });

  test('macOS picks the architecture the host reports', () {
    final UpdateAssetChoice? arm = selectUpdateAsset(
      _releaseAssets(),
      const UpdatePlatform(operatingSystem: 'macos', architecture: 'arm64'),
    );
    expect(arm!.asset.name, 'Lazer-v2.1.0-macOS-arm64.zip');
    final UpdateAssetChoice? intel = selectUpdateAsset(
      _releaseAssets(),
      const UpdatePlatform(operatingSystem: 'macos', architecture: 'x86_64'),
    );
    expect(intel!.asset.name, 'Lazer-v2.1.0-macOS-x86_64.zip');
  });

  test('Linux maps aarch64 to the arm64 build', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      _releaseAssets(),
      const UpdatePlatform(operatingSystem: 'linux', architecture: 'arm64'),
    );
    expect(choice!.asset.name, 'Lazer-v2.1.0-Linux-aarch64.AppImage');
    expect(choice.kind, UpdatePackageKind.appImage);
  });

  test('Android takes the universal APK', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      _releaseAssets(),
      const UpdatePlatform(operatingSystem: 'android', architecture: 'arm64'),
    );
    expect(choice!.asset.name, 'Lazer-v2.1.0-Android-universal.apk');
    expect(choice.kind, UpdatePackageKind.androidApk);
  });

  test('iOS and web have nothing to install', () {
    for (final String os in <String>['ios', 'web']) {
      expect(
        selectUpdateAsset(
          _releaseAssets(),
          UpdatePlatform(operatingSystem: os, architecture: 'arm64'),
        ),
        isNull,
        reason: os,
      );
    }
  });

  test('a release without a matching package installs nothing', () {
    expect(
      selectUpdateAsset(
        const <ReleaseAsset>[],
        const UpdatePlatform(operatingSystem: 'windows', architecture: 'x86_64'),
      ),
      isNull,
    );
    expect(
      selectUpdateAsset(
        <ReleaseAsset>[_asset('Lazer-v2.1.0-Linux-x86_64.AppImage')],
        const UpdatePlatform(operatingSystem: 'windows', architecture: 'x86_64'),
      ),
      isNull,
    );
  });

  test('an unlabelled architecture is still installable', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      <ReleaseAsset>[_asset('Lazer-v2.1.0-Windows.zip')],
      const UpdatePlatform(operatingSystem: 'windows', architecture: 'arm64'),
    );
    expect(choice!.asset.name, 'Lazer-v2.1.0-Windows.zip');
  });

  test('a mismatched architecture is never offered', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      <ReleaseAsset>[_asset('Lazer-v2.1.0-Windows-x86_64.zip')],
      const UpdatePlatform(operatingSystem: 'windows', architecture: 'arm64'),
    );
    expect(choice, isNull);
  });

  test('the checksum sidecar is skipped as a package', () {
    final UpdateAssetChoice? choice = selectUpdateAsset(
      <ReleaseAsset>[
        _asset('Lazer-v2.1.0-Windows-x86_64.zip.sha256'),
        _asset('Lazer-v2.1.0-Windows-x86_64.zip'),
      ],
      const UpdatePlatform(operatingSystem: 'windows', architecture: 'x86_64'),
    );
    expect(choice!.asset.name, 'Lazer-v2.1.0-Windows-x86_64.zip');
  });
}
