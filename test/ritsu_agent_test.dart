import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/gateway/music_gateway.dart';
import 'package:lazer_nextgen/ritsu/controller.dart';
import 'package:lazer_nextgen/ritsu/conversation.dart';
import 'package:lazer_nextgen/ritsu/model.dart';
import 'package:lazer_nextgen/ritsu/music.dart';
import 'package:lazer_nextgen/lyrics/imported_lyrics_store.dart';
import 'package:lazer_nextgen/ui/shell.dart';
import 'package:lazer_nextgen/ui/widgets.dart';
import 'package:lazer_nextgen/ritsu/page.dart';
import 'package:lazer_nextgen/state/app_state.dart';

class _Source extends MusicGateway {
  _Source(this.connectionId);
  @override
  final String connectionId;
  @override
  MusicProvider get provider =>
      MusicProvider(id: connectionId, name: connectionId);
  @override
  MusicUser? get user => null;
  @override
  Set<MusicCapability> get capabilities => {MusicCapability.search};
}

Track song(String source, String title) => Track(
  id: '$source:test:song:88',
  title: title,
  artist: 'Yuki',
  album: '',
  duration: Duration.zero,
  coverSeed: 0,
);

class _Lyrics extends ImportedLyricsStore {
  @override
  Future<String?> read(Track track) async =>
      '[00:01.00]First line\n[00:02.00]Second line';
}

class _State extends AppState {
  _State() : super(importedLyrics: _Lyrics());
  final searched = <String>[];
  Track? played;
  final sources = [
    _Source('unavailable'),
    _Source('approximate'),
    _Source('best'),
  ];
  @override
  List<MusicGateway> get searchSources => sources;
  @override
  List<MusicGateway> get musicConnections => sources;
  @override
  Future<SearchResults> searchOn(MusicGateway source, String query) async {
    searched.add(source.connectionId);
    if (source.connectionId == 'unavailable') throw StateError('offline');
    return SearchResults(
      tracks: [
        song(
          source.connectionId,
          source.connectionId == 'best' ? 'Blue night' : 'Blue morning',
        ),
      ],
    );
  }

  @override
  void playQueue(List<Track> tracks, {int startIndex = 0}) =>
      played = tracks[startIndex];
}

http.Response _reply(String reply) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'message': {'content': reply},
        },
      ],
      'usage': {
        'prompt_tokens': 64,
        'completion_tokens': 12,
        'prompt_tokens_details': {'cached_tokens': 16},
      },
    }),
  ),
  200,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _State state;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    state = _State();
    state.ritsuConfig = const RitsuConfig(
      endpoint: 'https://model.test/v1',
      model: 'compact',
    );
  });
  tearDown(() => state.dispose());

  testWidgets('sidebar follows the opt-in and closes a disabled Ritsu page', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(showSemanticsDebugger: false, home: AppShell(state: state)),
    );
    final rail = find.byWidgetPredicate(
      (w) => w is AppRailItem && w.label == 'Ritsu',
    );
    expect(rail, findsNothing);
    await state.setRitsuEnabled(true);
    await tester.pumpAndSettle();
    await tester.tap(rail);
    await tester.pumpAndSettle();
    expect(find.byType(RitsuPage), findsOneWidget);
    await state.setRitsuEnabled(false);
    await tester.pumpAndSettle();
    expect(rail, findsNothing);
    expect(find.byType(RitsuPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'playlist taste, song handles and paged lyrics use real library data',
    () async {
      final playlist = await state.createCrossPlatformPlaylist('Night driving');
      await state.addTrackToPlaylist(
        playlist.id,
        song('studio', 'Quiet night'),
      );
      final music = RitsuMusic(state, () {});
      final lists = await music.tool({'tool': 'lists'}) as Map;
      expect(lists['items'], [
        [1, 'Night driving', 1],
      ]);
      final songs = await music.tool({'tool': 'playlist', 'id': 1}) as Map;
      expect(songs['items'][0][1], 'Quiet night');
      final taste = await music.tool({'tool': 'taste'}) as Map;
      expect(taste['artists'], [
        ['Yuki', 1],
      ]);
      final lyrics =
          await music.tool({'tool': 'lyrics', 'id': 1, 'offset': 1}) as Map;
      expect(lyrics['lines'], ['Second line']);
    },
  );

  testWidgets(
    'search ranks other sources, sends a playable card and reopens history',
    (tester) async {
      expect(state.ritsuEnabled, isFalse);
      await state.setRitsuEnabled(true);
      final requests = <Json>[];
      final agent = RitsuController(
        state,
        readKey: (_) async => 'test-key',
        client: () => MockClient((r) async {
          expect(r.url.toString(), 'https://model.test/v1/chat/completions');
          expect(r.headers['Authorization'], 'Bearer test-key');
          final j = jsonDecode(r.body) as Json;
          requests.add(j);
          if (requests.length == 1) {
            expect(r.body, contains('data:image/png;base64,AA=='));
            return _reply('{"tool":"search","query":"Blue night Yuki"}');
          }
          expect(r.body, isNot(contains('base64,')));
          final result = jsonDecode(
            (j['messages'].last['content'] as String).split('TOOL DATA: ').last,
          );
          expect(result.first.sublist(1), ['Blue night', 'Yuki', 'best']);
          return _reply('{"reply":"Enjoy.","songs":[1,999,1]}');
        }),
      );
      await agent.send(
        'Send Blue night',
        const RitsuAttachment('cover.png', 'image/png', 'AA=='),
      );
      expect(
        state.searched,
        containsAll(['unavailable', 'approximate', 'best']),
      );
      expect(state.played, isNull);
      expect(agent.chat!.usage.input, 128);
      expect(agent.chat!.usage.cached, 32);
      expect(agent.chat!.lines.last.songs.single.id, 'best:test:song:88');
      agent.dispose();
      final restored = RitsuController(state);
      await restored.ready;
      expect(restored.history.single.lines.length, 2);
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          home: Scaffold(
            body: RitsuPage(agent: restored, state: state),
          ),
        ),
      );
      await tester.tap(find.text('Blue night'));
      expect(state.played!.id, 'best:test:song:88');
      await tester.pumpWidget(const SizedBox());
      restored.dispose();
    },
  );

  test(
    'turning off the agent during inference prevents follow-up tools',
    () async {
      await state.setRitsuEnabled(true);
      final started = Completer<void>(), finish = Completer<void>();
      final agent = RitsuController(
        state,
        readKey: (_) async => '',
        client: () => MockClient((r) async {
          started.complete();
          await finish.future;
          return _reply('{"tool":"search","query":"private"}');
        }),
      );
      final result = expectLater(
        agent.send('hello', null),
        throwsA(isA<RitsuFailure>()),
      );
      await started.future;
      await state.setRitsuEnabled(false);
      finish.complete();
      await result;
      expect(state.searched, isEmpty);
      expect(agent.chats, isEmpty);
      agent.dispose();
    },
  );

  test(
    'daily discovery resolves once per local date and restores the playable mix',
    () async {
      await state.setRitsuEnabled(true);
      var calls = 0;
      final agent = RitsuController(
        state,
        readKey: (_) async => '',
        client: () => MockClient((_) async {
          calls++;
          return _reply('{"picks":[["Blue night","Yuki"]]}');
        }),
      );
      final today = DateTime(2026, 12, 2);
      await agent.daily(today);
      await agent.daily(today);
      expect(calls, 1);
      expect(
        agent.chats[agent.dailyId(today)]!.lines.single.songs.single.title,
        'Blue night',
      );
      await agent.daily(today.add(const Duration(days: 1)));
      expect(calls, 2);
      agent.dispose();
      final reopened = RitsuController(state);
      await reopened.daily(today);
      expect(reopened.chats[reopened.dailyId(today)]!.usage.calls, 1);
      reopened.dispose();
    },
  );

  test(
    'accepts a literal custom endpoint and a legacy completion limit',
    () async {
      const config = RitsuConfig(
        endpoint: 'http://localhost:9020/llm/invoke?route=blue',
        model: 'private',
      );
      final requests = <Json>[];
      final client = MockClient((r) async {
        expect(r.url.toString(), config.endpoint);
        requests.add(jsonDecode(r.body) as Json);
        if (requests.length == 1) {
          return http.Response(
            '{"error":"unsupported parameter max_completion_tokens"}',
            400,
          );
        }
        return _reply('hello');
      });
      final response = await RitsuClient(
        config,
        '',
        client,
      ).complete('system', [const ModelMessage('user', 'hi')]);
      expect(response.$1, 'hello');
      expect(requests.first['max_completion_tokens'], 1024);
      expect(requests.last['max_tokens'], 1024);
      expect(requests.last.containsKey('max_completion_tokens'), isFalse);
      expect(
        const RitsuConfig(endpoint: 'https://model.test/gateway/').uri!.path,
        '/gateway/chat/completions',
      );
      client.close();
    },
  );

  test(
    'Ritsu creates, edits and probes a plugin and restores its files with the chat',
    () async {
      await state.setRitsuEnabled(true);
      var calls = 0;
      final agent = RitsuController(
        state,
        readKey: (_) async => '',
        client: () => MockClient((r) async {
          final request = jsonDecode(r.body);
          expect(r.body, isNot(contains('private-module-body')));
          Map lastResult() => jsonDecode(
            (request['messages'].last['content'] as String).substring(
              'TOOL DATA: '.length,
            ),
          );
          Object command;
          switch (calls++) {
            case 0:
              command = {
                'action': 'create',
                'type': 'other',
                'name': 'Counter',
              };
            case 1:
              expect(lastResult()['revision'], 1);
              command = {
                'action': 'write',
                'files': {'bonus.lua': '-- private-module-body\nreturn {n=2}'},
              };
            case 2:
              command = {
                'action': 'replace',
                'path': 'main.lua',
                'old': 'count = count + 1',
                'new': 'count = count + require("bonus").n',
              };
            case 3:
              command = {'action': 'run'};
            case 4:
              expect(lastResult()['runningRevision'], 3);
              command = {
                'action': 'call',
                'operation': 'page_event',
                'args': {'page': 'counter', 'id': 'tap'},
              };
            default:
              expect(lastResult()['result'], '2');
              return _reply('计数器已通过测试。');
          }
          return _reply(jsonEncode({'tool': 'plugin', ...command as Map}));
        }),
      );
      addTearDown(agent.dispose);
      await agent.send('做一个每次加二的计数器插件', null);
      expect(calls, 6);
      expect(agent.chat!.lines.last.text, '计数器已通过测试。');
      expect(state.pluginManager.plugins, isEmpty);
      final restored = RitsuController(state);
      addTearDown(restored.dispose);
      await restored.ready;
      expect(restored.chat!.draft!.files, agent.chat!.draft!.files);
      expect(restored.pluginTools.preview.revision, isNull);
    },
  );

  testWidgets(
    'workbench creates and edits a draft without contacting a model',
    (tester) async {
      await state.setRitsuEnabled(true);
      state.ritsuConfig = const RitsuConfig();
      final agent = RitsuController(state);
      await agent.ready;
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          home: Scaffold(
            body: RitsuPage(agent: agent, state: state),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.code));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Radio kit');
      await tester.pump();
      await tester.tap(find.text('创建插件草稿'));
      await tester.pumpAndSettle();
      expect(agent.chat!.draft!.manifest.name, 'Radio kit');
      await tester.tap(find.text('编辑'));
      await tester.pumpAndSettle();
      final editor = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      final updated = '${agent.chat!.draft!.files["main.lua"]}\n-- UI edit';
      await tester.enterText(editor, updated);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(agent.chat!.draft!.files['main.lua'], updated);
      expect(agent.chat!.usage.calls, 0);
      await tester.pumpWidget(const SizedBox());
      agent.dispose();
    },
  );

  test(
    'model debugs a suspended draft, reads selected observations, patches and verifies',
    () async {
      await state.setRitsuEnabled(true);
      const mod = '''return {score=function(x)
  local y = x + 3
  host.log("info", "LOG_MARKER")
  return y
end}''';
      final actions = <Map<String, dynamic>>[
        {'action': 'create', 'type': 'other', 'name': 'Probe'},
        {
          'action': 'write',
          'files': {
            'score.lua': mod,
            'main.lua': '''local m=require("score")
return {call=function(op)
  if op=="describe" then return {providers={}} end
  return m.score(4)
end}''',
          },
        },
        {'action': 'run'},
        {'action': 'lines', 'path': 'score.lua', 'line': 2, 'count': 1},
        {'cmd': 'break', 'file': 'score.lua', 'line': 2},
        {'cmd': 'call', 'operation': 'score'},
        {'cmd': 'over'},
        {'cmd': 'stack'},
        {
          'cmd': 'locals',
          'frame': 1,
          'names': ['y'],
        },
        {'cmd': 'continue', 'note': 'y=7, expected 8'},
        {'action': 'logs', 'limit': 4},
        {
          'action': 'replace',
          'path': 'score.lua',
          'old': 'x + 3',
          'new': 'x + 4',
          'note': 'fix off by one',
        },
        {'action': 'run'},
        {'action': 'call', 'operation': 'score'},
      ];
      var index = 0;
      final agent = RitsuController(
        state,
        readKey: (_) async => '',
        client: () => MockClient((r) async {
          final msgs = jsonDecode(r.body)['messages'] as List;
          if (index > 0) {
            final data = jsonDecode(
              (msgs.last['content'] as String).substring('TOOL DATA: '.length),
            );
            expect(data, isNot(containsPair('error', anything)));
            if (index == 4) expect(data['lines'][0][0], 2);
            if (index == 6 || index == 7) {
              expect(data['state'], 'paused');
              expect(data.containsKey('frames'), isFalse);
            }
            if (index == 8) expect(data['frames'][0][0], 'score.lua');
            if (index == 9) expect(data['locals'], {'y': 7});
            if (index == 10) expect(data['result'], '7');
            if (index == 11) expect(jsonEncode(data), contains('LOG_MARKER'));
            if (index > 11) expect(r.body, isNot(contains('LOG_MARKER')));
            if (index == 14) expect(data['result'], '8');
          }
          if (index == actions.length) return _reply('Verified');
          final action = actions[index++];
          return _reply(
            jsonEncode({'tool': 'plugin', 'action': 'debug', ...action}),
          );
        }),
      );
      addTearDown(agent.dispose);
      await agent.send('调试这个插件，修好后重新验证', null);
      expect(agent.chat!.lines.last.text, 'Verified');
      expect(agent.pluginTools.preview.runtime!.debugPause.value, isNull);
      expect(
        (await agent.pluginTools.preview.runtime!.debugControl(
          'status',
        ))['attached'],
        false,
      );
    },
  );

  test('keeps full local history while compacting the model request', () {
    final history = [
      for (var i = 0; i < 30; i++) ...[
        ChatLine('user', 'goal $i ${'旋律' * 150}'),
        ChatLine('assistant', 'reply $i'),
      ],
    ];
    final context = packContext('system', history, [
      const ModelMessage('user', 'next'),
    ], 4096);
    expect(context.compressed, greaterThan(0));
    expect(context.messages.first.text, contains('goal 0'));
    expect(context.messages.last.text, 'next');
    expect(context.tokens, lessThan(4096 - RitsuClient.outputLimit));
    expect(history.length, 60);
    expect(
      () =>
          packContext('system', [], [ModelMessage('user', '旋律' * 12000)], 4096),
      throwsA(isA<RitsuFailure>()),
    );
  });

  test(
    'Anthropic image payload and token accounting include both cache categories',
    () async {
      final api = RitsuClient(
        const RitsuConfig(
          endpoint: 'https://model.test/v1/messages',
          model: 'custom',
          protocol: RitsuProtocol.anthropic,
        ),
        'key',
        MockClient((req) async {
          expect(req.url.path, '/v1/messages');
          expect(req.headers['x-api-key'], 'key');
          final data = jsonDecode(req.body);
          expect(data['system'], 'assistant');
          expect(
            data['messages'][0]['content'][1]['source']['media_type'],
            'image/png',
          );
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'ok'},
              ],
              'usage': {
                'input_tokens': 15,
                'cache_creation_input_tokens': 5,
                'cache_read_input_tokens': 80,
                'output_tokens': 4,
              },
            }),
            200,
          );
        }),
      );
      final response = await api.complete('assistant', [
        const ModelMessage(
          'user',
          'see',
          RitsuAttachment('photo.png', 'image/png', 'AA=='),
        ),
      ]);
      expect(response.$2.input, 100);
      expect(response.$2.cached, 80);
      expect(ModelUsage.parse({}, false).cached, isNull);
      expect(
        const ModelMessage(
          'user',
          'see',
          RitsuAttachment('pic', 'image/png', 'AA=='),
        ).encode(false)['content'][1]['image_url']['url'],
        'data:image/png;base64,AA==',
      );
    },
  );
}
