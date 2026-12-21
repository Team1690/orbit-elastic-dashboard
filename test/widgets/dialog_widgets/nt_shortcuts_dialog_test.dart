import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:elastic_dashboard/services/hotkey_manager.dart';
import 'package:elastic_dashboard/services/nt_shortcuts.dart';
import 'package:elastic_dashboard/widgets/dialog_widgets/nt_shortcuts_dialog.dart';
import '../../test_util.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NTShortcutManager manager;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    manager = NTShortcutManager(
      ntConnection: createMockOfflineNT4(),
      preferences: await SharedPreferences.getInstance(),
    );
    await manager.setShortcuts([]);
  });

  tearDown(() {
    hotKeyManager.tearDown();
    HardwareKeyboard.instance.clearState();
  });

  Future<void> pumpDialog(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NTShortcutsDialog(manager: manager)),
      ),
    );
  }

  Future<void> recordKeys(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.tap(find.text('Click to record keys'));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pump();
  }

  testWidgets('Add, edit and delete a shortcut', (tester) async {
    await pumpDialog(tester);

    expect(find.text('No shortcuts yet'), findsOneWidget);
    expect(hotKeyManager.paused, isTrue);

    // Add
    await tester.tap(find.text('Add Shortcut'));
    await tester.pumpAndSettle();

    await recordKeys(tester, LogicalKeyboardKey.keyY);
    expect(find.text('Ctrl + Y'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '/Robot/Climb');
    await tester.tap(find.text('Toggle'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(manager.shortcuts.length, 1);
    expect(
      manager.shortcuts.single.keys,
      const KeyCombo(LogicalKeyboardKey.keyY, control: true),
    );
    expect(manager.shortcuts.single.topic, '/Robot/Climb');
    expect(manager.shortcuts.single.action, NTShortcutAction.toggle);
    expect(find.text('/Robot/Climb'), findsOneWidget);

    // Edit
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '/Robot/Climb2');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(manager.shortcuts.single.topic, '/Robot/Climb2');

    // Delete
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();

    expect(manager.shortcuts, isEmpty);
    expect(find.text('No shortcuts yet'), findsOneWidget);
  });

  testWidgets('Cannot reuse keys of another shortcut', (tester) async {
    await manager.setShortcuts([
      const NTShortcut(
        keys: KeyCombo(LogicalKeyboardKey.keyY, control: true),
        topic: '/Robot/Climb',
      ),
    ]);
    await pumpDialog(tester);

    await tester.tap(find.text('Add Shortcut'));
    await tester.pumpAndSettle();
    await recordKeys(tester, LogicalKeyboardKey.keyY);
    await tester.enterText(find.byType(TextField), '/Robot/Other');
    await tester.pump();

    expect(find.text('Already used for /Robot/Climb'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('Resumes hotkeys when closed', (tester) async {
    await pumpDialog(tester);
    expect(hotKeyManager.paused, isTrue);

    await tester.pumpWidget(const SizedBox());
    expect(hotKeyManager.paused, isFalse);
  });
}
