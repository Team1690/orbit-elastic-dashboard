import 'dart:convert';

import 'package:flutter/services.dart';

import 'package:dot_cast/dot_cast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:elastic_dashboard/services/hotkey_manager.dart';
import 'package:elastic_dashboard/services/log.dart';
import 'package:elastic_dashboard/services/nt4_client.dart';
import 'package:elastic_dashboard/services/nt4_type.dart';
import 'package:elastic_dashboard/services/nt_connection.dart';
import 'package:elastic_dashboard/services/settings.dart';

/// A key plus the modifiers that must be held with it.
class KeyCombo {
  final LogicalKeyboardKey key;
  final bool control;
  final bool shift;
  final bool alt;

  const KeyCombo(
    this.key, {
    this.control = false,
    this.shift = false,
    this.alt = false,
  });

  static final Set<LogicalKeyboardKey> modifierKeys = {
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  bool get hasModifier => control || shift || alt;

  List<KeyModifier> get modifiers => [
    if (control) KeyModifier.control,
    if (shift) KeyModifier.shift,
    if (alt) KeyModifier.alt,
  ];

  String get label {
    String keyName = key.keyLabel.trim().isNotEmpty
        ? key.keyLabel
        : (key.debugName ?? 'Key ${key.keyId}');
    return [
      if (control) 'Ctrl',
      if (shift) 'Shift',
      if (alt) 'Alt',
      keyName,
    ].join(' + ');
  }

  HotKey toHotKey() => HotKey(key, modifiers: modifiers);

  /// Whether [hotKey] is triggered by exactly this combination.
  bool matches(HotKey hotKey) {
    if (hotKey.logicalKey != key) return false;
    // A hotkey without modifiers fires regardless of the modifiers held
    if (hotKey.modifiers == null) return true;
    return hotKey.modifiers!.toSet().containsAll(modifiers) &&
        modifiers.toSet().containsAll(hotKey.modifiers!);
  }

  Map<String, dynamic> toJson() => {
    'key': key.keyId,
    'control': control,
    'shift': shift,
    'alt': alt,
  };

  static KeyCombo? fromJson(Map<String, dynamic> json) {
    int? keyId = tryCast<int>(json['key']);
    if (keyId == null) return null;

    return KeyCombo(
      LogicalKeyboardKey.findKeyByKeyId(keyId) ?? LogicalKeyboardKey(keyId),
      control: tryCast<bool>(json['control']) ?? false,
      shift: tryCast<bool>(json['shift']) ?? false,
      alt: tryCast<bool>(json['alt']) ?? false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KeyCombo &&
      other.key == key &&
      other.control == control &&
      other.shift == shift &&
      other.alt == alt;

  @override
  int get hashCode => Object.hash(key, control, shift, alt);
}

enum NTShortcutAction {
  setTrue('Set True'),
  setFalse('Set False'),
  toggle('Toggle');

  final String label;

  const NTShortcutAction(this.label);
}

/// A keyboard shortcut that writes to a boolean NetworkTables topic.
class NTShortcut {
  final KeyCombo keys;
  final String topic;
  final NTShortcutAction action;

  const NTShortcut({
    required this.keys,
    required this.topic,
    this.action = NTShortcutAction.setTrue,
  });

  Map<String, dynamic> toJson() => {
    ...keys.toJson(),
    'topic': topic,
    'action': action.name,
  };

  static NTShortcut? fromJson(Map<String, dynamic> json) {
    KeyCombo? keys = KeyCombo.fromJson(json);
    String? topic = tryCast<String>(json['topic']);
    if (keys == null || topic == null || topic.isEmpty) return null;

    return NTShortcut(
      keys: keys,
      topic: topic,
      action:
          NTShortcutAction.values.asNameMap()[json['action']] ??
          NTShortcutAction.setTrue,
    );
  }
}

/// Owns the user's NT shortcuts: persists them and binds them to hotkeys.
class NTShortcutManager {
  final NTConnection ntConnection;
  final SharedPreferences preferences;

  /// Used until the user saves their own list.
  static final List<NTShortcut> defaults = [
    for (final (key, name) in [
      (LogicalKeyboardKey.keyG, 'ResetGyro'),
      (LogicalKeyboardKey.keyW, 'ResetConveyFaults'),
      (LogicalKeyboardKey.keyZ, 'ResetSwerveHeading'),
      (LogicalKeyboardKey.keyA, 'ResetIntakeOpener'),
      (LogicalKeyboardKey.keyT, 'ResetTurret'),
      (LogicalKeyboardKey.keyC, 'ResetCanopy'),
    ])
      NTShortcut(
        keys: KeyCombo(key, control: true),
        topic: '/Match/Commander/$name',
      ),
  ];

  late List<NTShortcut> _shortcuts = _load();
  final List<HotKey> _hotKeys = [];
  final Map<String, NT4Subscription> _subscriptions = {};

  NTShortcutManager({required this.ntConnection, required this.preferences});

  List<NTShortcut> get shortcuts => List.unmodifiable(_shortcuts);

  /// Hotkeys registered by anything other than this manager.
  List<HotKey> get builtInHotKeys => hotKeyManager.registeredHotKeyList
      .where((hotKey) => !_hotKeys.contains(hotKey))
      .toList();

  List<NTShortcut> _load() {
    String? jsonString = preferences.getString(PrefKeys.ntShortcuts);
    if (jsonString == null) return List.of(defaults);

    try {
      List<Object?> rawList = tryCast(jsonDecode(jsonString)) ?? [];
      return rawList
          .whereType<Map<String, dynamic>>()
          .map(NTShortcut.fromJson)
          .nonNulls
          .toList();
    } catch (e) {
      logger.error('Failed to load NT shortcuts, using defaults', e);
      return List.of(defaults);
    }
  }

  Future<void> setShortcuts(List<NTShortcut> shortcuts) async {
    _shortcuts = List.of(shortcuts);
    registerAll();
    await preferences.setString(
      PrefKeys.ntShortcuts,
      jsonEncode(_shortcuts.map((e) => e.toJson()).toList()),
    );
  }

  /// (Re)binds every shortcut. They take priority over built-in hotkeys.
  void registerAll() {
    for (HotKey hotKey in _hotKeys) {
      hotKeyManager.unregister(hotKey);
    }
    _hotKeys.clear();

    for (NTShortcut shortcut in _shortcuts) {
      HotKey hotKey = shortcut.keys.toHotKey();
      hotKeyManager.register(
        hotKey,
        callback: () => trigger(shortcut),
        priority: true,
      );
      _hotKeys.add(hotKey);
    }

    // Toggling needs the current value, so keep those topics subscribed
    Set<String> toggleTopics = _shortcuts
        .where((e) => e.action == NTShortcutAction.toggle)
        .map((e) => e.topic)
        .toSet();
    for (String topic in _subscriptions.keys.toList()) {
      if (!toggleTopics.contains(topic)) {
        ntConnection.unSubscribe(_subscriptions.remove(topic)!);
      }
    }
    for (String topic in toggleTopics) {
      _subscriptions.putIfAbsent(topic, () => ntConnection.subscribe(topic));
    }
  }

  void trigger(NTShortcut shortcut) {
    NT4Topic? topic = ntConnection.getTopicFromName(shortcut.topic);
    if (topic == null) {
      logger.warning(
        'Shortcut ${shortcut.keys.label} ignored, ${shortcut.topic} is not announced',
      );
      return;
    }
    if (topic.type.dataType != NT4DataType.boolean) {
      logger.warning(
        'Shortcut ${shortcut.keys.label} ignored, ${shortcut.topic} is a ${topic.type.name}, not a boolean',
      );
      return;
    }

    bool value = switch (shortcut.action) {
      NTShortcutAction.setTrue => true,
      NTShortcutAction.setFalse => false,
      NTShortcutAction.toggle =>
        !(tryCast<bool>(
              _subscriptions[shortcut.topic]?.value ??
                  ntConnection.getLastAnnouncedValue(shortcut.topic),
            ) ??
            false),
    };

    logger.info('Shortcut ${shortcut.keys.label}: ${shortcut.topic} = $value');
    ntConnection.publishTopic(topic);
    ntConnection.updateDataFromTopic(topic, value);
  }
}
