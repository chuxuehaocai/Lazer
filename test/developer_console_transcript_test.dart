import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/diagnostics/console_session.dart';
import 'package:lazer_nextgen/diagnostics/developer_console.dart';
import 'package:lazer_nextgen/diagnostics/exception_policy.dart';
import 'package:lazer_nextgen/theme/apple_design.dart';
import 'package:lazer_nextgen/ui/developer_console_page.dart';

const _transcriptKey = ValueKey('developer-console-transcript');

class _Session extends ConsoleSession {
  _Session(this.entries, {this.logs = ''});

  @override
  final List<ConsoleEntry> entries;
  @override
  final String logs;
  @override
  bool get enabled => true;
  @override
  bool get busy => false;
  @override
  final List<String> history = [];
  @override
  Future<void> execute(String input) async => history.add(input);
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String> report() async => logs;
}

Widget _host(Widget child) => MaterialApp(
  showSemanticsDebugger: false,
  theme: buildAppleTheme().copyWith(platform: TargetPlatform.windows),
  home: Scaffold(body: child),
);

Finder _inTranscript(Finder matching) =>
    find.descendant(of: find.byKey(_transcriptKey), matching: matching);

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

void main() {
  late List<MethodCall> platformCalls;

  setUp(() {
    platformCalls = <MethodCall>[];
  });

  void captureClipboard(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platformCalls.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
  }

  String? copiedText() {
    for (final call in platformCalls.reversed) {
      if (call.method == 'Clipboard.setData') {
        return (call.arguments as Map<Object?, Object?>)['text'] as String?;
      }
    }
    return null;
  }

  testWidgets('Enter sends a Lua line and history preserves the next draft', (
    tester,
  ) async {
    final session = _Session(const []);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    final input = find.byKey(const ValueKey('developer-console-input'));
    const command = 'host.pages.page_push(host.pages.oobe)';
    await tester.enterText(input, command);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(session.history, [command]);
    final controller = tester.widget<TextField>(input).controller!;
    expect(controller.text, isEmpty);

    await tester.enterText(input, 'pages.');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    expect(controller.text, command);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(controller.text, 'pages.');
  });

  testWidgets('console transcript paints every line into one text block', (
    tester,
  ) async {
    final session = _Session(const <ConsoleEntry>[
      ConsoleEntry('1 + 2', input: true),
      ConsoleEntry('3'),
      ConsoleEntry('bad argument', error: true),
    ]);
    addTearDown(session.dispose);

    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    await tester.pump();

    // One text widget carries the whole transcript; nothing is one box per line.
    expect(find.byKey(_transcriptKey), findsOneWidget);
    expect(_inTranscript(find.byType(SelectableText)), findsNothing);
    final text = tester.widget<Text>(_inTranscript(find.byType(Text)));
    expect(text.textSpan!.toPlainText(), '> 1 + 2\n3\nbad argument');
  });

  testWidgets('selection and copy span several lines of the transcript', (
    tester,
  ) async {
    captureClipboard(tester);
    final session = _Session(const <ConsoleEntry>[
      ConsoleEntry('north line'),
      ConsoleEntry('south line'),
    ]);
    addTearDown(session.dispose);

    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    await tester.pump();

    // Ctrl+A takes the whole block, not just the line under the cursor.
    await tester.tap(find.byKey(_transcriptKey));
    await tester.pump();
    await _press(tester, LogicalKeyboardKey.keyA);
    await _press(tester, LogicalKeyboardKey.keyC);
    expect(copiedText(), 'north line\nsouth line');

    // A single mouse drag selects across the line break.
    await tester.pump(const Duration(milliseconds: 400));
    final rect = tester.getRect(_inTranscript(find.byType(Text)));
    final drag = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await drag.down(Offset(rect.left + 2, rect.top + rect.height * 0.25));
    await tester.pump();
    await drag.moveTo(Offset(rect.left + 70, rect.top + rect.height * 0.75));
    await tester.pump();
    await drag.up();
    await tester.pump();
    await _press(tester, LogicalKeyboardKey.keyC);
    final dragged = copiedText();
    expect(dragged, isNotNull);
    expect(dragged, contains('north'));
    expect(dragged, contains('\n'));
    expect(dragged, contains('south'));
  });

  testWidgets('live log tab also renders as a single selectable block', (
    tester,
  ) async {
    final session = _Session(
      const <ConsoleEntry>[],
      logs: '[a] one\n[b] two\n[c] three',
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    await tester.pump();
    await tester.tap(find.text('实时日志'));
    await tester.pump();

    final text = tester.widget<Text>(_inTranscript(find.byType(Text)));
    expect(text.textSpan!.toPlainText(), '[a] one\n[b] two\n[c] three');
  });

  testWidgets('Lua log tab keeps only the Lua VM events', (tester) async {
    final session = _Session(
      const <ConsoleEntry>[],
      logs:
          '[lua.vm] crash {"plugin":"demo"}\n'
          '[console] execute {"kind":"lua"}\n'
          '[lua] started {"plugin":"demo"}\n'
          '[lua.plugin] info {"plugin":"demo"}',
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    await tester.pump();
    await tester.tap(find.text('Lua 日志'));
    await tester.pump();

    final text = tester.widget<Text>(_inTranscript(find.byType(Text)));
    expect(
      text.textSpan!.toPlainText(),
      '[lua.vm] crash {"plugin":"demo"}\n'
      '[lua] started {"plugin":"demo"}\n'
      '[lua.plugin] info {"plugin":"demo"}',
    );
  });

  testWidgets('the error dialog option is off by default and toggles', (
    tester,
  ) async {
    await ExceptionPolicy.shared.setDialogEnabled(false);
    addTearDown(() => ExceptionPolicy.shared.setDialogEnabled(false));
    final session = _Session(const <ConsoleEntry>[ConsoleEntry('1 + 2')]);
    addTearDown(session.dispose);

    await tester.pumpWidget(
      _host(DeveloperConsoleView.remote(session: session)),
    );
    await tester.pump();

    final toggle = find.byKey(const ValueKey('developer-console-error-dialog'));
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(ExceptionPolicy.shared.dialogEnabled, isFalse);

    await tester.tap(toggle);
    await tester.pump();
    expect(tester.widget<Switch>(toggle).value, isTrue);
    expect(ExceptionPolicy.shared.dialogEnabled, isTrue);
  });
}
