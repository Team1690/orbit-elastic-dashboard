import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:collection/collection.dart';

import 'package:elastic_dashboard/services/hotkey_manager.dart';
import 'package:elastic_dashboard/services/nt4_type.dart';
import 'package:elastic_dashboard/services/nt_shortcuts.dart';
import 'package:elastic_dashboard/widgets/dialog_widgets/networktables_topic_dialog.dart';

/// Lists the user's NT shortcuts and lets them add, edit and delete them.
/// Changes are saved as soon as they are made.
class NTShortcutsDialog extends StatefulWidget {
  final NTShortcutManager manager;

  const NTShortcutsDialog({super.key, required this.manager});

  @override
  State<NTShortcutsDialog> createState() => _NTShortcutsDialogState();
}

class _NTShortcutsDialogState extends State<NTShortcutsDialog> {
  late List<NTShortcut> _shortcuts = List.of(widget.manager.shortcuts);

  @override
  void initState() {
    super.initState();
    // Keep shortcuts from firing while the user records new ones
    hotKeyManager.paused = true;
  }

  @override
  void dispose() {
    hotKeyManager.paused = false;
    super.dispose();
  }

  void _save(List<NTShortcut> shortcuts) {
    setState(() => _shortcuts = shortcuts);
    widget.manager.setShortcuts(shortcuts);
  }

  Future<void> _edit([int? index]) async {
    NTShortcut? result = await showDialog<NTShortcut>(
      context: context,
      builder: (context) => _NTShortcutEditor(
        manager: widget.manager,
        initial: index != null ? _shortcuts[index] : null,
        others: [
          for (int i = 0; i < _shortcuts.length; i++)
            if (i != index) _shortcuts[i],
        ],
      ),
    );
    if (result == null) return;

    List<NTShortcut> updated = List.of(_shortcuts);
    if (index != null) {
      updated[index] = result;
    } else {
      updated.add(result);
    }
    _save(updated);
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme = Theme.of(context);

    return AlertDialog(
      title: const Text('Keyboard Shortcuts'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Each shortcut writes to a boolean NetworkTables topic.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            if (_shortcuts.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24.0),
                child: Center(child: Text('No shortcuts yet')),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _shortcuts.length,
                  itemBuilder: (context, index) {
                    NTShortcut shortcut = _shortcuts[index];
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: SizedBox(
                        width: 130,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: _KeyComboChip(shortcut.keys),
                        ),
                      ),
                      title: Text(
                        shortcut.topic,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(shortcut.action.label),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Edit',
                            icon: const Icon(Icons.edit_outlined),
                            onPressed: () => _edit(index),
                          ),
                          IconButton(
                            tooltip: 'Delete',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () =>
                                _save(List.of(_shortcuts)..removeAt(index)),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () => _edit(),
          icon: const Icon(Icons.add),
          label: const Text('Add Shortcut'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _KeyComboChip extends StatelessWidget {
  final KeyCombo keys;

  const _KeyComboChip(this.keys);

  @override
  Widget build(BuildContext context) {
    ColorScheme colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6.0),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Text(
        keys.label,
        style: Theme.of(context).textTheme.labelLarge,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// Pops with the new [NTShortcut], or `null` on cancel.
class _NTShortcutEditor extends StatefulWidget {
  final NTShortcutManager manager;
  final NTShortcut? initial;

  /// The other shortcuts, which this one may not share keys with.
  final List<NTShortcut> others;

  const _NTShortcutEditor({
    required this.manager,
    required this.initial,
    required this.others,
  });

  @override
  State<_NTShortcutEditor> createState() => _NTShortcutEditorState();
}

class _NTShortcutEditorState extends State<_NTShortcutEditor> {
  late KeyCombo? _keys = widget.initial?.keys;
  late NTShortcutAction _action =
      widget.initial?.action ?? NTShortcutAction.setTrue;
  late final TextEditingController _topicController = TextEditingController(
    text: widget.initial?.topic ?? '',
  );

  @override
  void dispose() {
    _topicController.dispose();
    super.dispose();
  }

  NTShortcut? get _duplicate =>
      widget.others.firstWhereOrNull((e) => e.keys == _keys);

  bool get _overridesBuiltIn =>
      _keys != null && widget.manager.builtInHotKeys.any(_keys!.matches);

  bool get _canSave =>
      _keys != null &&
      _topicController.text.trim().isNotEmpty &&
      _duplicate == null;

  void _pickTopic() {
    showDialog(
      context: context,
      builder: (context) => NetworkTablesTopicDialog(
        ntConnection: widget.manager.ntConnection,
        topicFilter: (topic) => topic.type.dataType == NT4DataType.boolean,
        onTopicSelected: (topic) {
          if (topic != null) _topicController.text = topic;
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme = Theme.of(context);
    NTShortcut? duplicate = _duplicate;

    String? keysMessage;
    Color? keysMessageColor;
    if (duplicate != null) {
      keysMessage = 'Already used for ${duplicate.topic}';
      keysMessageColor = theme.colorScheme.error;
    } else if (_overridesBuiltIn) {
      keysMessage = 'Replaces a built-in dashboard shortcut';
      keysMessageColor = Colors.orange;
    } else if (_keys != null && !_keys!.hasModifier) {
      keysMessage = 'Without Ctrl, Shift or Alt this also fires while typing';
      keysMessageColor = Colors.orange;
    }

    return AlertDialog(
      title: Text(widget.initial == null ? 'Add Shortcut' : 'Edit Shortcut'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Keys', style: theme.textTheme.labelLarge),
            const SizedBox(height: 4),
            _KeyRecorder(
              value: _keys,
              onRecorded: (keys) => setState(() => _keys = keys),
            ),
            if (keysMessage != null)
              Padding(
                padding: const EdgeInsets.only(top: 4.0),
                child: Text(
                  keysMessage,
                  style: theme.textTheme.bodySmall!.copyWith(
                    color: keysMessageColor,
                  ),
                ),
              ),
            const SizedBox(height: 16),
            TextField(
              controller: _topicController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'Topic',
                hintText: '/Match/Commander/ResetGyro',
                suffixIcon: IconButton(
                  tooltip: 'Choose from NetworkTables',
                  icon: const Icon(Icons.list),
                  onPressed: _pickTopic,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text('Action', style: theme.textTheme.labelLarge),
            const SizedBox(height: 4),
            SegmentedButton<NTShortcutAction>(
              showSelectedIcon: false,
              segments: [
                for (NTShortcutAction action in NTShortcutAction.values)
                  ButtonSegment(value: action, label: Text(action.label)),
              ],
              selected: {_action},
              onSelectionChanged: (selection) =>
                  setState(() => _action = selection.first),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _canSave
              ? () => Navigator.of(context).pop(
                  NTShortcut(
                    keys: _keys!,
                    topic: _topicController.text.trim(),
                    action: _action,
                  ),
                )
              : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

/// Click, then press a key combination to record it. Escape cancels.
class _KeyRecorder extends StatefulWidget {
  final KeyCombo? value;
  final ValueChanged<KeyCombo> onRecorded;

  const _KeyRecorder({required this.value, required this.onRecorded});

  @override
  State<_KeyRecorder> createState() => _KeyRecorderState();
}

class _KeyRecorderState extends State<_KeyRecorder> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'Key recorder');

  bool get _recording => _focusNode.hasFocus;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // Swallow everything while recording so Tab, Enter, etc. don't leak
    if (event is! KeyDownEvent ||
        KeyCombo.modifierKeys.contains(event.logicalKey)) {
      return KeyEventResult.handled;
    }

    HardwareKeyboard keyboard = HardwareKeyboard.instance;
    if (event.logicalKey != LogicalKeyboardKey.escape ||
        keyboard.isControlPressed ||
        keyboard.isShiftPressed ||
        keyboard.isAltPressed) {
      widget.onRecorded(
        KeyCombo(
          event.logicalKey,
          control: keyboard.isControlPressed,
          shift: keyboard.isShiftPressed,
          alt: keyboard.isAltPressed,
        ),
      );
    }
    _focusNode.unfocus();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    ColorScheme colorScheme = Theme.of(context).colorScheme;

    return Focus(
      focusNode: _focusNode,
      skipTraversal: true,
      onKeyEvent: _onKeyEvent,
      child: ExcludeFocus(
        child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(44),
            alignment: Alignment.centerLeft,
            side: BorderSide(
              color: _recording ? colorScheme.primary : colorScheme.outline,
              width: _recording ? 2 : 1,
            ),
          ),
          onPressed: () =>
              _recording ? _focusNode.unfocus() : _focusNode.requestFocus(),
          icon: Icon(_recording ? Icons.fiber_manual_record : Icons.keyboard),
          label: Text(
            _recording
                ? 'Press a key combination… (Esc to cancel)'
                : widget.value?.label ?? 'Click to record keys',
          ),
        ),
      ),
    );
  }
}
