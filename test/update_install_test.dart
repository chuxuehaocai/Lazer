import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/updates/update_install.dart';

void main() {
  group('macBundlePathFor', () {
    test('finds the bundle that owns the binary', () {
      expect(
        macBundlePathFor('/Applications/Lazer.app/Contents/MacOS/lazer_nextgen'),
        '/Applications/Lazer.app',
      );
    });

    test('handles a bundle outside /Applications', () {
      expect(
        macBundlePathFor(
          '/Users/me/Applications/Lazer.app/Contents/MacOS/lazer_nextgen',
        ),
        '/Users/me/Applications/Lazer.app',
      );
    });

    test('reports nothing for a binary that is not in a bundle', () {
      expect(macBundlePathFor('/usr/local/bin/lazer'), isNull);
      expect(macBundlePathFor('/Applications/Lazer.app/lazer'), isNull);
    });
  });

  group('staged download cleanup', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('lazer-update-prune-');
    });

    tearDown(() async {
      if (root.existsSync()) await root.delete(recursive: true);
    });

    test('removes old files, keeps fresh ones', () async {
      final File stale = File('${root.path}/old.zip')
        ..writeAsBytesSync(<int>[1]);
      final File fresh = File('${root.path}/new.zip')
        ..writeAsBytesSync(<int>[2]);
      stale.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 30)),
      );

      await pruneUpdateWorkDirectory(root, olderThan: const Duration(days: 7));

      expect(stale.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
    });

    test('a staging directory is swept with the archives', () async {
      final Directory staging = Directory('${root.path}/staging')
        ..createSync();
      File('${staging.path}/lazer_nextgen.exe').writeAsBytesSync(<int>[3]);

      // A zero window means "everything older than right now", which is what
      // the launch-time sweep does to a leftover from an earlier version.
      await pruneUpdateWorkDirectory(root, olderThan: Duration.zero);

      expect(staging.existsSync(), isFalse);
    });

    test('a missing directory is not an error', () async {
      await pruneUpdateWorkDirectory(
        Directory('${root.path}/does-not-exist'),
      );
    });
  });
}
