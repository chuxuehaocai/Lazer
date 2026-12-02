@TestOn('vm')
library;

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/plugin_manager.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/ritsu/plugin_draft.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'all three Ritsu starter ZIPs install and expose their declared behavior',
    () async {
      final root = await Directory.systemTemp.createTemp('ritsu-install-');
      final manager = PluginManager(
        rootDirectory: Directory('${root.path}/plugins'),
      );
      addTearDown(() async {
        manager.dispose();
        await manager.shutdownSettled;
        await root.delete(recursive: true);
      });
      for (final type in PluginType.values) {
        final draft = RitsuPluginDraft.create(
          '20${type.index}',
          type,
          'Starter ${type.name}',
        );
        final plugin = await manager.importZip(
          draft.zip(),
          expectedId: draft.id,
          expectedVersion: '1.0.0',
        );
        expect(plugin.error, isNull);
        expect(plugin.manifest.type, type);
        switch (type) {
          case PluginType.gateway:
            final gateway = plugin.gateways.single;
            final search = await gateway.search('My radio');
            expect(search.songs.items.single.title, 'My radio');
            expect((await gateway.search('missing')).songs.items, isEmpty);
            await plugin.runtime!.invoke('setting_changed', {
              'id': 'stream_url',
              'value': 'https://example.com/radio',
            });
            expect(
              (await gateway.stream(
                search.songs.items.single.id,
              )).uri.toString(),
              'https://example.com/radio',
            );
          case PluginType.theme:
            expect(plugin.theme, isNotNull);
          case PluginType.other:
            expect(plugin.pages.single.id, 'counter');
            expect(
              await plugin.runtime!.invoke('page_event', {
                'page': 'counter',
                'id': 'tap',
              }),
              1,
            );
            expect(
              await plugin.runtime!.invoke('page_event', {
                'page': 'counter',
                'id': 'tap',
              }),
              2,
            );
        }
      }
    },
  );
}
