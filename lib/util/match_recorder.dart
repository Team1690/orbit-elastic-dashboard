import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:elastic_dashboard/services/nt4_client.dart';
import 'package:elastic_dashboard/services/nt_connection.dart';
import 'package:elastic_dashboard/util/csv_logger.dart';
import 'package:elastic_dashboard/util/run_folders.dart';
import 'package:elastic_dashboard/util/screen_recorder.dart';

/// Records the screen during a run.
class RunRecorder {
  const RunRecorder();

  bool get isRecording => ScreenRecorder.isRecording;

  void start(Directory directory) => ScreenRecorder.start(directory);

  Future<void> stop() => ScreenRecorder.stop();

  Future<void> mergeRecordings(Directory directory) =>
      ScreenRecorder.mergeRecordings(directory);
}

/// Starts a run (screen recording + CSV log) when the robot is enabled, and
/// finishes it once the robot stops: right after a disable or disconnect in
/// practice, or once the match is over when FMS is attached.
class MatchRecorder {
  MatchRecorder({
    required this.ntConnection,
    required this.runFolders,
    required this.csvLogger,
    required this.promptRunName,
    required this.dismissRunNamePrompt,
    this.recorder = const RunRecorder(),
    this.recordingStopDelay = const Duration(seconds: 5),
    this.matchDuration = const Duration(seconds: 160),
  });

  final NTConnection ntConnection;
  final RunFolders runFolders;
  final CsvLogger csvLogger;
  final RunRecorder recorder;

  /// Asks for a finished run's name; null discards it.
  final Future<String?> Function(FinishedRun run) promptRunName;

  /// Closes an open [promptRunName].
  final VoidCallback dismissRunNamePrompt;

  final Duration recordingStopDelay;
  final Duration matchDuration;

  bool _hasGameEnded = false;
  bool _isRobotConnected = true;
  bool _isFMSConnected = false;
  bool _isEnabled = false;

  /// FMS was attached at some point during the current run.
  bool _runWithFMS = false;
  Timer? _stopRecordingTimer;
  Timer? _hasGameEndedTimer;

  /// The run whose name dialog is open.
  FinishedRun? _namingRun;

  /// Completes when the last finished run has been saved.
  Future<void> get lastSave => _lastSave;
  Future<void> _lastSave = Future.value();

  void start() {
    final NT4Subscription enabledSubscription = ntConnection.subscribe(
      '/Match/Enabled',
    );

    final NT4Subscription fmsConnectedSubscription = ntConnection.subscribe(
      '/Match/FMSConnected',
    );
    fmsConnectedSubscription.listen((fmsConnected, _) {
      _isFMSConnected = fmsConnected == true;
      if (_isFMSConnected && runFolders.hasActiveRun) _runWithFMS = true;
      // The field detaches after the match; nothing else re-checks then
      if (!_isFMSConnected && !_isEnabled) _closeStream();
    });

    enabledSubscription.listen((enabled, _) async {
      _isEnabled = enabled == true;
      if (enabled == true) {
        //enable
        _stopRecordingTimer?.cancel();
        _stopRecordingTimer = null;

        if (_namingRun != null) {
          _resumeNamingRun();
        } else if (!recorder.isRecording) {
          final Directory runDir = runFolders.startRun();
          csvLogger.beginRun(runDir);
          recorder.start(runDir);
          _runWithFMS = _isFMSConnected;
          _startGameEndedTimer();
        } else {
          // Keep the match timer from the first enable running, so the
          // auto -> teleop enable doesn't stop the match from ever ending
          runFolders.markRunResumed();
        }
      } else {
        // disable
        runFolders.markRunEnd();
        _closeStream();
      }
    });

    final NT4Subscription logNameSub = ntConnection.subscribe('/Log/LogName');
    logNameSub.listen((value, _) async {
      if (value is String && value.trim().isNotEmpty) {
        await csvLogger.startLog(value.trim());
      }
    });
    // subscribeAll so an identical header (robot uses keepDuplicates) is
    // still delivered
    final NT4Subscription headerSub = ntConnection.subscribeAll('/Log/Header');
    headerSub.listen((value, _) {
      if (value is String && value.isNotEmpty) {
        csvLogger.setHeader(value);
      }
    });

    final NT4Subscription titlesSub = ntConnection.subscribe('/Log/Titles');

    titlesSub.listen((titles, _) {
      if (titles is String && titles.isNotEmpty) {
        csvLogger.addTitles(titles);
      }
    });

    // subscribeAll so the server sends every robot loop's row, not just the
    // latest value every 100ms
    final NT4Subscription titlesDataSub = ntConnection.subscribeAll(
      '/Log/TitlesData',
      0.02,
    );
    titlesDataSub.listen((data, _) {
      if (!csvLogger.isLogging || data == null) return;
      if (data is List) {
        // trailing "," to match the robot's CSVWriter
        final String row = '${data.map((e) => e.toString()).join(',')},';
        csvLogger.addLine(row);
      }
    });

    ntConnection.addDisconnectedListener(_onRobotDisconnected);
    ntConnection.addConnectedListener(_onRobotConnected);
  }

  void _closeStream() {
    debugPrint('Stopping recording waiting for timer');
    _stopRecordingTimer?.cancel();
    _stopRecordingTimer = Timer(recordingStopDelay, () {
      if ((_hasGameEnded || !_isFMSConnected) &&
          (!_isRobotConnected || !_isEnabled)) {
        _stopRecordingTimer = null;
        // Already finished (e.g. the game-ended timer or a repeated disable
        // while the name dialog is open); finishing again would overwrite
        // the run's log with the rows sent while disabled
        if (!runFolders.hasActiveRun) return;
        _lastSave = _finishRun();
      }
    });
  }

  Future<void> _finishRun() async {
    debugPrint('Stopped recording');
    await recorder.stop();
    // Save the log together with the recording, inside the run folder, before
    // anything else (merging, renaming, the name dialog) can fail
    csvLogger.endRun();
    final Directory? runDir = runFolders.currentRun;
    if (runDir != null) await recorder.mergeRecordings(runDir);
    final FinishedRun? run = await runFolders.finishRun(
      csvLogger.logName,
      withFMS: _runWithFMS,
    );
    // Match runs are already named after their log
    if (run != null && !run.isMatch) {
      await _promptRunName(run);
    }
  }

  /// Lets the user rename a finished run, or discard it into the JUNK folder.
  Future<void> _promptRunName(FinishedRun run) async {
    _namingRun = run;
    final String? name = await promptRunName(run);

    // Closed because the robot was enabled again and the run continued
    if (!identical(_namingRun, run)) return;
    _namingRun = null;

    if (name == null) {
      await runFolders.junkRun(run);
    } else if (name != run.baseName) {
      await runFolders.renameRun(run, name);
    }
  }

  /// Re-enabled while the name dialog is open: closes it and continues
  /// recording and logging into the same run folder and files.
  void _resumeNamingRun() {
    final FinishedRun run = _namingRun!;
    debugPrint('[CSV] resuming run ${run.directory.path}');
    _namingRun = null;
    dismissRunNamePrompt();

    runFolders.resumeRun(run);
    csvLogger.resumeRun(run.directory);
    recorder.start(run.directory);
    _startGameEndedTimer();
  }

  /// Counts the match length from the run's first enable.
  void _startGameEndedTimer() {
    _hasGameEndedTimer?.cancel();
    _hasGameEnded = false;
    _hasGameEndedTimer = Timer(matchDuration, () {
      _hasGameEnded = true;
      _closeStream();
    });
  }

  void _onRobotDisconnected() {
    _isRobotConnected = false;
    runFolders.markRunEnd();
    _closeStream();
  }

  void _onRobotConnected() {
    _isRobotConnected = true;
  }

  Future<void> dispose() async {
    _stopRecordingTimer?.cancel();
    _hasGameEndedTimer?.cancel();
    ntConnection.removeDisconnectedListener(_onRobotDisconnected);
    ntConnection.removeConnectedListener(_onRobotConnected);

    await csvLogger.dispose();
  }
}
