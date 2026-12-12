import 'dart:async';
import 'dart:io';

import 'package:elastic_dashboard/util/run_folders.dart';

/// Writes the robot's CSV log next to the screen recording, the same way the
/// recording is written: continuously while the run records.
///
/// The log belongs to the recording, not to the robot's log name:
/// - [beginRun] when a recording starts: rows are collected from then on.
/// - Rows are appended to `<run folder>/<log name>.csv` every second, so the
///   file is on disk even if the run never finishes (app closed, robot
///   rebooted, field disconnect...).
/// - [endRun] when the recording stops: rewrites the whole file, now with the
///   header the robot sends on disable.
class CsvLogger {
  CsvLogger({
    required this.runFolders,
    this.flushInterval = const Duration(seconds: 1),
    this.nameWindow = const Duration(seconds: 3),
  });

  final RunFolders runFolders;
  final Duration flushInterval;

  /// The robot's `/Log/LogName` before any enable (CSVLogger.java). It is
  /// re-sent on every robot boot, so it never names a run.
  static const String robotDefaultLogName = 'no log :(';

  /// Names arriving this soon after a run starts belong to it (the robot
  /// sends the name on the same enable). Later ones (a re-enable in the
  /// same run) don't rename it.
  final Duration nameWindow;

  static final RegExp _invalidNameChars = RegExp(r'[\\/:*?"<>|]');

  /// The latest name the robot sent.
  String? _robotLogName;

  String? _header;
  String _titles = '';

  // Current run
  Directory? _runDir;
  String? _runLogName;
  DateTime? _runStart;
  final List<String> _lines = [];

  /// Rows already appended to the file on disk.
  int _flushedLines = 0;

  /// Name of the file on disk for this run, once one was written.
  String? _fileName;
  Timer? _flushTimer;

  /// True while a run is recording; rows are only kept then.
  bool get isLogging => _runDir != null;
  bool get linesIsEmpty => _lines.isEmpty;
  int get lineCount => _lines.length;

  /// The current run's log name.
  String? get logName => _runLogName ?? _robotLogName;

  /// Called when the robot publishes a log name.
  Future<void> startLog(String logName) async {
    if (logName == robotDefaultLogName) return;
    final String sanitized = logName.replaceAll(_invalidNameChars, '_');
    _robotLogName = sanitized;

    final DateTime? start = _runStart;
    if (start != null && DateTime.now().difference(start) <= nameWindow) {
      _runLogName = sanitized;
    }
  }

  void setHeader(String header) {
    _header = header;
  }

  /// The robot publishes the titles once, so keep them whenever they arrive.
  void addTitles(String titles) {
    _titles = titles;
  }

  /// A row that arrived while no run was recording, with its arrival time.
  String? _rowBeforeRun;
  DateTime? _rowBeforeRunTime;

  void addLine(String csvLine) {
    if (!isLogging) {
      // The robot's first row comes with the enable, often just before the
      // dashboard starts the run: keep it for [beginRun]
      _rowBeforeRun = csvLine;
      _rowBeforeRunTime = DateTime.now();
      return;
    }
    if (_lines.isNotEmpty && _lines.last == csvLine) return; // exact repeat
    _lines.add(csvLine);
  }

  /// A recording started in [directory].
  void beginRun(Directory directory) {
    _flushTimer?.cancel();
    _runDir = directory;
    _runLogName = _robotLogName;
    _runStart = DateTime.now();
    _lines.clear();
    final DateTime? rowTime = _rowBeforeRunTime;
    if (_rowBeforeRun != null &&
        rowTime != null &&
        _runStart!.difference(rowTime) <= const Duration(milliseconds: 500)) {
      _lines.add(_rowBeforeRun!);
    }
    _rowBeforeRun = null;
    _rowBeforeRunTime = null;
    _flushedLines = 0;
    _fileName = null;
    // Create the file right away, like the video
    _writeAll();
    _flushTimer = Timer.periodic(flushInterval, (_) => _flush());
    print('[CSV] beginRun: ${directory.path} name=$_runLogName');
  }

  /// A finished run continues in [directory] (re-enabled while its name
  /// dialog was open): keeps its rows and log name.
  void resumeRun(Directory directory) {
    _flushTimer?.cancel();
    _runDir = directory;
    // Keep the name: the robot sends a new one on this enable
    _runStart = null;
    _flushTimer = Timer.periodic(flushInterval, (_) => _flush());
    print('[CSV] resumeRun: ${directory.path} name=$_runLogName');
  }

  /// The recording stopped: writes the complete log into the run folder.
  /// Call before the run folder is renamed.
  void endRun() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_runDir == null) return;
    _writeAll();
    print('[CSV] endRun: ${_lines.length} rows -> ${_runDir!.path}');
    _runDir = null;
  }

  /// Appends the rows that arrived since the last flush.
  void _flush() {
    final Directory? dir = _runDir;
    if (dir == null || _lines.length <= _flushedLines) return;

    final String name = _runLogName ?? 'log';
    if (_fileName != null && _fileName != name) {
      // The run got its real name: rewrite the file under it
      _writeAll();
      return;
    }

    try {
      final File file = _file(dir, name);
      final StringBuffer buffer = StringBuffer();
      if (_fileName == null) {
        dir.createSync(recursive: true);
        _writePreamble(buffer);
      }
      for (int i = _flushedLines; i < _lines.length; i++) {
        buffer.writeln(_lines[i]);
      }
      file.writeAsStringSync(
        buffer.toString(),
        mode: _fileName == null ? FileMode.write : FileMode.append,
        flush: true,
      );
      _fileName = name;
      _flushedLines = _lines.length;
    } catch (e) {
      print('[CSV] flush failed: $e');
    }
  }

  /// Rewrites the run's whole file (header, titles, every row). Written even
  /// with no rows, so every recording has its log file.
  void _writeAll() {
    final Directory? dir = _runDir;
    if (dir == null) return;

    final String name = _runLogName ?? 'log';
    try {
      dir.createSync(recursive: true);
      final StringBuffer buffer = StringBuffer();
      _writePreamble(buffer);
      for (final String line in _lines) {
        buffer.writeln(line);
      }
      _file(dir, name).writeAsStringSync(buffer.toString(), flush: true);

      // Remove the file written under an earlier name
      final String? oldName = _fileName;
      if (oldName != null && oldName != name) {
        final File old = _file(dir, oldName);
        if (old.existsSync()) old.deleteSync();
      }
      _fileName = name;
      _flushedLines = _lines.length;
    } catch (e) {
      print('[CSV] failed to save log in ${dir.path}: $e');
    }
  }

  void _writePreamble(StringBuffer buffer) {
    final String? header = _header;
    if (header != null && header.isNotEmpty) {
      buffer.write(header);
      if (!header.endsWith('\n')) buffer.writeln();
    }
    if (_titles.isNotEmpty) buffer.writeln(_titles);
  }

  static File _file(Directory dir, String name) =>
      File('${dir.path}${Platform.pathSeparator}$name.csv');

  /// In case the app closes: saves what was recorded so far.
  Future<void> dispose() async {
    _flushTimer?.cancel();
    if (_runDir != null) _writeAll();
  }
}
