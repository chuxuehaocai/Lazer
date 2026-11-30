import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/diagnostics/exception_dialog.dart';
import 'package:lazer_nextgen/diagnostics/exception_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => ExceptionPolicy.shared.setDialogEnabled(false));

  group('ExceptionPolicy', () {
    test('ignores uncaught errors by default', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final policy = ExceptionPolicy();
      await policy.load();
      expect(policy.dialogEnabled, isFalse);
    });

    test('persists the developer choice across launches', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final policy = ExceptionPolicy();
      await policy.load();
      await policy.setDialogEnabled(true);
      expect(policy.dialogEnabled, isTrue);

      final restored = ExceptionPolicy();
      await restored.load();
      expect(restored.dialogEnabled, isTrue);

      await restored.setDialogEnabled(false);
      final again = ExceptionPolicy();
      await again.load();
      expect(again.dialogEnabled, isFalse);
    });
  });

  group('UncaughtErrorPresenter', () {
    testWidgets('stays quiet until the developer option is on', (tester) async {
      await ExceptionPolicy.shared.setDialogEnabled(false);
      final navigatorKey = GlobalKey<NavigatorState>();
      final presenter = UncaughtErrorPresenter(navigatorKey);
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          navigatorKey: navigatorKey,
          home: const Scaffold(body: Text('host')),
        ),
      );

      unawaited(
        presenter.show(StateError('boom'), StackTrace.fromString('#0 demo')),
      );
      await tester.pump();
      expect(find.byType(UncaughtErrorDialog), findsNothing);
      expect(presenter.showing, isFalse);
    });

    testWidgets('shows one dialog with the error and its stack', (
      tester,
    ) async {
      await ExceptionPolicy.shared.setDialogEnabled(true);
      final navigatorKey = GlobalKey<NavigatorState>();
      final presenter = UncaughtErrorPresenter(navigatorKey);
      await tester.pumpWidget(
        MaterialApp(
          showSemanticsDebugger: false,
          navigatorKey: navigatorKey,
          home: const Scaffold(body: Text('host')),
        ),
      );

      unawaited(
        presenter.show(StateError('boom'), StackTrace.fromString('#0 demo')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(UncaughtErrorDialog), findsOneWidget);
      expect(find.textContaining('boom'), findsWidgets);
      expect(find.textContaining('#0 demo'), findsWidgets);

      // A second error while the dialog is open must not stack another route.
      unawaited(
        presenter.show(const FormatException('second'), StackTrace.empty),
      );
      await tester.pump();
      expect(find.byType(UncaughtErrorDialog), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('uncaught-error-dismiss')));
      await tester.pumpAndSettle();
      expect(find.byType(UncaughtErrorDialog), findsNothing);
      expect(presenter.showing, isFalse);
    });
  });
}
