import 'dart:convert';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:elastic_dashboard/services/hotkey_manager.dart';
import 'package:elastic_dashboard/services/nt4_client.dart';
import 'package:elastic_dashboard/services/nt4_type.dart';
import 'package:elastic_dashboard/services/nt_shortcuts.dart';
import 'package:elastic_dashboard/services/settings.dart';
import '../test_util.mocks.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences preferences;
  late MockNTConnection ntConnection;
  final NT4Topic boolTopic = NT4Topic(
    name: '/Match/Commander/ResetGyro',
    type: NT4Type.boolean(),
    properties: {},
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();

    ntConnection = MockNTConnection();
    when(ntConnection.getTopicFromName(any)).thenReturn(null);
    when(ntConnection.getTopicFromName(boolTopic.name)).thenReturn(boolTopic);
    when(ntConnection.getLastAnnouncedValue(any)).thenReturn(null);
    when(ntConnection.subscribe(any)).thenReturn(MockNT4Subscription());
  });

  tearDown(() {
    hotKeyManager.tearDown();
    HardwareKeyboard.instance.clearState();
  });

  test('KeyCombo JSON round trip and label', () {
    const KeyCombo keys = KeyCombo(
      LogicalKeyboardKey.keyG,
      control: true,
      shift: true,
    );

    expect(KeyCombo.fromJson(keys.toJson()), keys);
    expect(keys.label, 'Ctrl + Shift + G');
  });

  test('Uses Commander defaults until shortcuts are saved', () async {
    NTShortcutManager manager = NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    );

    expect(manager.shortcuts.length, NTShortcutManager.defaults.length);
    expect(
      manager.shortcuts.first.keys,
      const KeyCombo(LogicalKeyboardKey.keyG, control: true),
    );

    await manager.setShortcuts([]);

    expect(preferences.getString(PrefKeys.ntShortcuts), '[]');
    expect(
      NTShortcutManager(
        ntConnection: ntConnection,
        preferences: preferences,
      ).shortcuts,
      isEmpty,
    );
  });

  test('Loads saved shortcuts', () {
    preferences.setString(
      PrefKeys.ntShortcuts,
      jsonEncode([
        const NTShortcut(
          keys: KeyCombo(LogicalKeyboardKey.f5, alt: true),
          topic: '/Test/Bool',
          action: NTShortcutAction.toggle,
        ).toJson(),
        {'topic': '/Missing/Key'},
      ]),
    );

    List<NTShortcut> shortcuts = NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    ).shortcuts;

    expect(shortcuts.length, 1);
    expect(
      shortcuts.first.keys,
      const KeyCombo(LogicalKeyboardKey.f5, alt: true),
    );
    expect(shortcuts.first.topic, '/Test/Bool');
    expect(shortcuts.first.action, NTShortcutAction.toggle);
  });

  test('Key press sets the topic and overrides built-in hotkeys', () async {
    int builtInCalls = 0;
    hotKeyManager.register(
      HotKey(LogicalKeyboardKey.keyG, modifiers: [KeyModifier.control]),
      callback: () => builtInCalls++,
    );

    NTShortcutManager manager = NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    );
    await manager.setShortcuts([
      NTShortcut(
        keys: const KeyCombo(LogicalKeyboardKey.keyG, control: true),
        topic: boolTopic.name,
      ),
    ]);

    expect(manager.builtInHotKeys.length, 1);

    await simulateKeyDownEvent(LogicalKeyboardKey.control);
    await simulateKeyDownEvent(LogicalKeyboardKey.keyG);
    await simulateKeyUpEvent(LogicalKeyboardKey.keyG);

    verify(ntConnection.publishTopic(boolTopic)).called(1);
    verify(ntConnection.updateDataFromTopic(boolTopic, true)).called(1);
    expect(builtInCalls, 0);
  });

  test('Paused hotkeys do not fire', () async {
    NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    ).registerAll();
    hotKeyManager.paused = true;

    await simulateKeyDownEvent(LogicalKeyboardKey.control);
    await simulateKeyDownEvent(LogicalKeyboardKey.keyG);
    await simulateKeyUpEvent(LogicalKeyboardKey.keyG);

    verifyNever(ntConnection.updateDataFromTopic(any, any));
  });

  test('Actions write the right value', () {
    NTShortcutManager manager = NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    );
    NTShortcut shortcut(NTShortcutAction action) => NTShortcut(
      keys: const KeyCombo(LogicalKeyboardKey.keyG, control: true),
      topic: boolTopic.name,
      action: action,
    );

    manager.trigger(shortcut(NTShortcutAction.setFalse));
    verify(ntConnection.updateDataFromTopic(boolTopic, false)).called(1);

    when(ntConnection.getLastAnnouncedValue(boolTopic.name)).thenReturn(true);
    manager.trigger(shortcut(NTShortcutAction.toggle));
    verify(ntConnection.updateDataFromTopic(boolTopic, false)).called(1);

    when(ntConnection.getLastAnnouncedValue(boolTopic.name)).thenReturn(false);
    manager.trigger(shortcut(NTShortcutAction.toggle));
    verify(ntConnection.updateDataFromTopic(boolTopic, true)).called(1);
  });

  test('Ignores unannounced and non-boolean topics', () {
    NT4Topic doubleTopic = NT4Topic(
      name: '/Test/Double',
      type: NT4Type.double(),
      properties: {},
    );
    when(
      ntConnection.getTopicFromName(doubleTopic.name),
    ).thenReturn(doubleTopic);

    NTShortcutManager manager = NTShortcutManager(
      ntConnection: ntConnection,
      preferences: preferences,
    );
    for (String topic in ['/Not/Announced', doubleTopic.name]) {
      manager.trigger(
        NTShortcut(
          keys: const KeyCombo(LogicalKeyboardKey.keyG, control: true),
          topic: topic,
        ),
      );
    }

    verifyNever(ntConnection.publishTopic(any));
    verifyNever(ntConnection.updateDataFromTopic(any, any));
  });
}
