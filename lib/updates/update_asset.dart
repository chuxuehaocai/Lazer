import 'host_platform.dart';
import 'update_checker.dart';

/// How a downloaded release package is applied to an installed app.
enum UpdatePackageKind {
  /// A ZIP holding the Windows bundle's files at its root.
  windowsZip,

  /// A ZIP holding `Lazer.app`.
  macosZip,

  /// A single-file AppImage; replacing it is the whole update.
  appImage,

  /// An APK the platform installer takes over.
  androidApk,
}

/// The host an update is being selected for.
///
/// Values are injected rather than read from `Platform` inside the rules so the
/// selection can be exercised for every operating system from one test process.
class UpdatePlatform {
  const UpdatePlatform({
    required this.operatingSystem,
    required this.architecture,
  });

  /// `windows`, `macos`, `linux`, `android`, `ios` or `web`.
  final String operatingSystem;

  /// A release-asset spelling: `x86_64`, `arm64` or `universal`.
  final String architecture;

  /// This build's host.
  static UpdatePlatform get current => UpdatePlatform(
    operatingSystem: hostOperatingSystem(),
    architecture: hostArchitecture(),
  );

  @override
  String toString() => '$operatingSystem-$architecture';
}

/// A release asset that can be installed on this host, plus its checksum.
class UpdateAssetChoice {
  const UpdateAssetChoice({
    required this.asset,
    required this.kind,
    this.checksum,
  });

  final ReleaseAsset asset;
  final UpdatePackageKind kind;

  /// The sibling `<asset>.sha256` file, when the release publishes one.
  final ReleaseAsset? checksum;

  @override
  String toString() => '${asset.name} (${kind.name})';
}

/// Picks the asset that belongs on [platform], or null when the release has
/// nothing this host can install.
///
/// The naming comes from `.github/workflows/build.yml`: archives are staged as
/// `Lazer-<tag>-<Platform>-<arch>.<ext>`. Matching is therefore on words rather
/// than on a fixed string, so a change in tag spelling cannot silently break
/// updates.
UpdateAssetChoice? selectUpdateAsset(
  List<ReleaseAsset> assets,
  UpdatePlatform platform,
) {
  final _AssetMatcher? matcher = _matcherFor(platform.operatingSystem);
  if (matcher == null) return null;
  final String wanted = _canonicalArch(platform.architecture);

  ReleaseAsset? best;
  int bestScore = -1;
  for (final ReleaseAsset asset in assets) {
    final String name = asset.name.toLowerCase();
    if (name.endsWith('.sha256')) continue;
    if (!matcher.extensions.any(name.endsWith)) continue;
    if (!matcher.words.any(name.contains)) continue;
    final int score = _architectureScore(name, wanted, matcher.archWords);
    if (score > bestScore) {
      best = asset;
      bestScore = score;
    }
  }
  if (best == null || bestScore < 0) return null;
  return UpdateAssetChoice(
    asset: best,
    kind: matcher.kind,
    checksum: _checksumFor(assets, best),
  );
}

/// Scores one candidate name against the wanted architecture.
///
/// A build for this exact architecture wins over a universal one, a build for a
/// different architecture loses to both, and a name that says nothing about the
/// architecture is neutral so an unlabelled archive still updates.
int _architectureScore(String name, String wanted, Set<String> allWords) {
  String? found;
  for (final String word in allWords) {
    if (name.contains(word)) {
      found = _canonicalArch(word);
      break;
    }
  }
  if (found == null) return 0;
  if (found == 'universal') return 1;
  return found == wanted ? 2 : -1;
}

String _canonicalArch(String raw) {
  final String value = raw.trim().toLowerCase();
  if (value == 'x86_64' || value == 'x64' || value == 'amd64') return 'x86_64';
  if (value == 'arm64' || value == 'aarch64') return 'arm64';
  if (value == 'universal' || value == 'universal2') return 'universal';
  return value;
}

ReleaseAsset? _checksumFor(List<ReleaseAsset> assets, ReleaseAsset asset) {
  final String wanted = '${asset.name}.sha256'.toLowerCase();
  for (final ReleaseAsset candidate in assets) {
    if (candidate.name.toLowerCase() == wanted) return candidate;
  }
  return null;
}

class _AssetMatcher {
  const _AssetMatcher({
    required this.kind,
    required this.words,
    required this.extensions,
    required this.archWords,
  });

  final UpdatePackageKind kind;

  /// Any of these appearing in the lower-cased asset name identifies the
  /// platform.
  final List<String> words;
  final List<String> extensions;
  final Set<String> archWords;
}

const Set<String> _commonArchWords = <String>{
  'x86_64',
  'x64',
  'amd64',
  'arm64',
  'aarch64',
  'universal',
};

_AssetMatcher? _matcherFor(String operatingSystem) => switch (operatingSystem) {
  'windows' => const _AssetMatcher(
    kind: UpdatePackageKind.windowsZip,
    words: <String>['windows'],
    extensions: <String>['.zip'],
    archWords: _commonArchWords,
  ),
  'macos' => const _AssetMatcher(
    kind: UpdatePackageKind.macosZip,
    words: <String>['macos', 'osx', 'darwin'],
    extensions: <String>['.zip'],
    archWords: _commonArchWords,
  ),
  'linux' => const _AssetMatcher(
    kind: UpdatePackageKind.appImage,
    words: <String>['linux'],
    extensions: <String>['.appimage'],
    archWords: _commonArchWords,
  ),
  'android' => const _AssetMatcher(
    kind: UpdatePackageKind.androidApk,
    words: <String>['android'],
    extensions: <String>['.apk'],
    archWords: _commonArchWords,
  ),
  _ => null,
};
