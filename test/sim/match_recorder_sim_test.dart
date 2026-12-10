// Runs MatchRecorder against the robot code simulation.
//
// Needs the robot sim running with the HAL websocket extension
// (`wpi.sim.addWebsocketsServer()`), NT on 127.0.0.1:5810 and the HAL
// websocket on 127.0.0.1:3300. Skipped unless ROBOT_SIM=1:
//
//   ROBOT_SIM=1 flutter test test/sim/match_recorder_sim_test.dart
//
// The dashboard connects through a TCP proxy (127.0.0.2:5810) so the robot
// can be "unplugged" (silent, like a pulled cable or a dead robot) or
// "rebooted" (connection closed). Matches are scaled down: 4s auto, 3s gap,
// 12s teleop, with a 17s match timer (real: 160s for ~163s).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:elastic_dashboard/services/nt4_client.dart';
import 'package:elastic_dashboard/services/nt4_type.dart';
import 'package:elastic_dashboard/services/nt_connection.dart';
import 'package:elastic_dashboard/services/struct_schemas/nt_struct.dart';
import 'package:elastic_dashboard/util/csv_logger.dart';
import 'package:elastic_dashboard/util/match_recorder.dart';
import 'package:elastic_dashboard/util/run_folders.dart';

const String _proxyAddress = '127.0.0.2';
const Duration _matchTimer = Duration(seconds: 17);

void main() {
  test(
    'match recorder against robot sim',
    () async {
      HttpOverrides.global = null;
      final Stopwatch clock = Stopwatch()..start();
      void log(String msg) => print(
        '[${(clock.elapsedMilliseconds / 1000).toStringAsFixed(1).padLeft(6)}] $msg',
      );

      final _Proxy proxy = _Proxy();
      await proxy.start();

      final _Ds ds = _Ds();
      await ds.connect();

      // Our own connection straight to the robot, for the sim match number
      final NT4Client driver = NT4Client(
        serverBaseAddress: '127.0.0.1',
        schemaManager: SchemaManager(),
      );
      final NT4Topic matchNumberTopic = driver.publishNewTopic(
        '/Sim/MatchNumber',
        NT4Type.int(),
      );
      void setMatchNumber(int n) => driver.addSample(matchNumberTopic, n);

      final Directory root = Directory.systemTemp.createTempSync('match_sim_');
      log('output: ${root.path}');
      final RunFolders runFolders = RunFolders(
        rootDirectory: Directory('${root.path}/CSVLogs'),
      );
      final CsvLogger csvLogger = CsvLogger(runFolders: runFolders);
      final _FakeRecorder recorder = _FakeRecorder(log);

      // Name dialog: keeps the name after 2s unless told to stay open
      bool leaveDialogOpen = false;
      Completer<String?>? dialog;
      final NTConnection nt = NTConnection(_proxyAddress);
      final MatchRecorder matchRecorder = MatchRecorder(
        ntConnection: nt,
        runFolders: runFolders,
        csvLogger: csvLogger,
        recorder: recorder,
        matchDuration: _matchTimer,
        promptRunName: (run) {
          log('name dialog opened for ${run.directory.path.split('/').last}');
          final Completer<String?> c = Completer();
          dialog = c;
          if (!leaveDialogOpen) {
            Timer(const Duration(seconds: 2), () {
              if (!c.isCompleted) c.complete(run.baseName);
            });
          }
          return c.future;
        },
        dismissRunNamePrompt: () {
          log('name dialog dismissed (run resumed)');
          if (dialog?.isCompleted == false) dialog!.complete(null);
        },
      )..start();
      nt.addConnectedListener(() => log('dashboard: NT connected'));
      nt.addDisconnectedListener(() => log('dashboard: NT disconnected'));

      Future<void> wait(num seconds) =>
          Future.delayed(Duration(milliseconds: (seconds * 1000).round()));

      Future<void> waitConnected() async {
        for (int i = 0; i < 100 && !nt.isNT4Connected; i++) {
          await wait(0.2);
        }
        expect(nt.isNT4Connected, isTrue, reason: 'dashboard never connected');
        await wait(1);
      }

      final List<String> failures = [];
      final List<String> summary = [];

      Directory dateDir() => runFolders.todayDirectory;
      Set<String> listing() => dateDir().existsSync()
          ? dateDir().listSync().map((e) => e.path.split(RegExp(r'[\\/]')).last).toSet()
          : {};

      /// Runs [body] and checks the run folders it made.
      Future<void> scenario(
        String name,
        String description,
        Future<void> Function() body, {
        required List<RegExp> expectFolders,
        Duration settle = const Duration(seconds: 9),
      }) async {
        log('=== $name: $description');
        final Set<String> before = listing();
        await body();
        await Future.delayed(settle);
        await matchRecorder.lastSave;

        final List<String> made = (listing().difference(before)).toList()
          ..sort();
        final List<String> problems = [];
        if (made.length != expectFolders.length) {
          problems.add('expected ${expectFolders.length} folder(s), got $made');
        }
        for (int i = 0; i < made.length && i < expectFolders.length; i++) {
          if (!expectFolders[i].hasMatch(made[i])) {
            problems.add('folder ${made[i]} doesn\'t match ${expectFolders[i].pattern}');
          }
        }
        final List<String> details = [];
        for (final String folder in made) {
          final Directory dir = Directory('${dateDir().path}/$folder');
          final List<File> files = dir.listSync().whereType<File>().toList();
          final List<File> csvs =
              files.where((f) => f.path.endsWith('.csv')).toList();
          final int videos =
              files.where((f) => f.path.endsWith('.mp4')).length;
          if (csvs.isEmpty) problems.add('$folder has no CSV');
          for (final File csv in csvs) {
            final List<String> lines = csv.readAsLinesSync();
            final String csvName = csv.path.split(RegExp(r'[\\/]')).last;
            details.add('$folder/$csvName: ${lines.length} lines');
            if (lines.length < 20) problems.add('$csvName has only ${lines.length} lines');
          }
          details.add('$folder: $videos video(s)');
        }
        if (runFolders.hasActiveRun) problems.add('run still active (not saved)');

        for (final String d in details) {
          log('   $d');
        }
        if (problems.isEmpty) {
          log('PASS $name');
          summary.add('PASS  $name');
        } else {
          log('FAIL $name: ${problems.join('; ')}');
          summary.add('FAIL  $name: ${problems.join('; ')}');
          failures.add(name);
        }
      }

      Future<void> fmsMatch(int number, {Future<void> Function()? midTeleop}) async {
        setMatchNumber(number);
        ds.set(enabled: false, auto: true, fms: true);
        await wait(2);
        log('match $number: auto');
        ds.set(enabled: true, auto: true, fms: true);
        await wait(4);
        log('match $number: auto -> teleop gap');
        ds.set(enabled: false, auto: false, fms: true);
        await wait(3);
        log('match $number: teleop');
        ds.set(enabled: true, auto: false, fms: true);
        if (midTeleop != null) {
          await wait(4);
          await midTeleop();
        } else {
          await wait(12);
        }
      }

      /// A robot that lost power comes back disabled and off the field.
      Future<void> rebootRobot() async {
        ds.set(enabled: false, fms: false);
        setMatchNumber(0);
        await wait(1);
        proxy.restore();
        await waitConnected();
      }

      ds.set(enabled: false, fms: false);
      setMatchNumber(0);
      await waitConnected();

      // ---------------- practice (no FMS) ----------------
      await scenario('practice_full', 'DS practice: auto, gap, teleop, disable', () async {
        ds.set(enabled: true, auto: true);
        await wait(4);
        ds.set(enabled: false, auto: false);
        await wait(1);
        ds.set(enabled: true, auto: false);
        await wait(12);
        log('disable');
        ds.set(enabled: false);
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);

      await scenario('practice_reboot_midrun', 'robot connection closed mid-run, stays down', () async {
        ds.set(enabled: true);
        await wait(6);
        log('robot connection closed');
        proxy.close();
        await wait(10);
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);
      await rebootRobot();

      await scenario('practice_unplugged_midrun', 'cable pulled mid-run (silent), stays down', () async {
        ds.set(enabled: true);
        await wait(6);
        log('cable pulled');
        proxy.blackhole();
        await wait(14);
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);
      await rebootRobot();

      await scenario('practice_unplugged_replugged', 'cable pulled mid-run, robot disables, replugged after 10s', () async {
        ds.set(enabled: true);
        await wait(6);
        log('cable pulled');
        proxy.blackhole();
        await wait(1);
        ds.set(enabled: false);
        await wait(9);
        log('cable replugged');
        proxy.restore();
        await waitConnected();
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);

      await scenario('practice_blip', '2s cable blip while enabled, run continues', () async {
        ds.set(enabled: true);
        await wait(5);
        log('blip');
        proxy.blackhole();
        await wait(2);
        proxy.restore();
        await wait(8);
        log('disable');
        ds.set(enabled: false);
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);

      await scenario('practice_resume_while_naming', 're-enable while the name dialog is open', () async {
        leaveDialogOpen = true;
        ds.set(enabled: true);
        await wait(5);
        ds.set(enabled: false);
        await wait(8);
        log('re-enable with dialog open');
        ds.set(enabled: true);
        await wait(5);
        ds.set(enabled: false);
        await wait(8);
        leaveDialogOpen = false;
        if (dialog?.isCompleted == false) dialog!.complete('resumed_run');
      }, expectFolders: [RegExp(r'^resumed_run_\d+sec$')]);

      // ---------------- FMS matches ----------------
      await scenario('fms_full', 'full match, FMS detaches 8s later', () async {
        await fmsMatch(12);
        log('match end');
        ds.set(enabled: false, fms: true);
        await wait(8);
        log('FMS detached');
        ds.set(enabled: false, fms: false);
      }, expectFolders: [RegExp(r'^log12_\d+sec$')]);

      await scenario('fms_poweroff_after_match', 'robot powered off 1s after the match, before FMS detaches', () async {
        await fmsMatch(13);
        log('match end');
        ds.set(enabled: false, fms: true);
        await wait(1);
        log('robot powered off');
        proxy.blackhole();
        await wait(6);
      }, expectFolders: [RegExp(r'^log13_\d+sec$')]);
      await rebootRobot();

      await scenario('fms_blip_midmatch', '3s cable blip in teleop, match continues', () async {
        await fmsMatch(14, midTeleop: () async {
          log('blip');
          proxy.blackhole();
          await wait(3);
          proxy.restore();
          await wait(5);
        });
        log('match end');
        ds.set(enabled: false, fms: true);
        await wait(8);
        ds.set(enabled: false, fms: false);
      }, expectFolders: [RegExp(r'^log14_\d+sec$')]);

      await scenario('fms_dead_midmatch', 'robot dies mid-teleop and stays dead', () async {
        await fmsMatch(15, midTeleop: () async {
          log('robot died');
          proxy.blackhole();
          await wait(12);
        });
      }, expectFolders: [RegExp(r'^log15_\d+sec$')]);
      await rebootRobot();

      await scenario('fms_back_to_back', 'match 16 then match 17 without restarting anything', () async {
        await fmsMatch(16);
        ds.set(enabled: false, fms: true);
        await wait(8);
        await fmsMatch(17);
        ds.set(enabled: false, fms: true);
        await wait(3);
      }, expectFolders: [RegExp(r'^log16_\d+sec$'), RegExp(r'^log17_\d+sec$')]);
      ds.set(enabled: false, fms: false);
      await wait(7);

      await scenario('practice_after_fms', 'practice run right after matches', () async {
        ds.set(enabled: true);
        await wait(6);
        ds.set(enabled: false);
      }, expectFolders: [RegExp(r'^Run_\d+_\d+sec$')]);

      print('\n==== SUMMARY (output in ${root.path}) ====');
      summary.forEach(print);
      await matchRecorder.dispose();
      expect(failures, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 20)),
    skip: Platform.environment['ROBOT_SIM'] != '1'
        ? 'needs the robot sim, run with ROBOT_SIM=1'
        : false,
  );
}

/// Drives the simulated Driver Station through the HAL websocket.
class _Ds {
  late WebSocket _ws;

  Future<void> connect() async {
    _ws = await WebSocket.connect('ws://127.0.0.1:3300/wpilibws');
    _ws.listen((_) {});
  }

  void set({required bool enabled, bool auto = false, bool fms = false}) {
    _ws.add(
      jsonEncode({
        'type': 'DriverStation',
        'device': '',
        'data': {
          '>ds': true,
          '>enabled': enabled,
          '>autonomous': auto,
          '>fms': fms,
          '>new_data': true,
        },
      }),
    );
  }
}

/// Forwards the dashboard's NT connection to the robot, and can cut it.
class _Proxy {
  late ServerSocket _server;
  final List<Socket> _sockets = [];
  bool _blackholed = false;
  bool _refusing = false;

  Future<void> start() async {
    _server = await ServerSocket.bind(_proxyAddress, 5810);
    _server.listen((Socket client) async {
      if (_refusing) {
        client.destroy();
        return;
      }
      if (_blackholed) {
        // Like connecting to an unplugged robot: no answer, then a timeout
        _sockets.add(client);
        client.listen((_) {}, onError: (_) {});
        Timer(const Duration(seconds: 20), client.destroy);
        return;
      }
      final Socket robot;
      try {
        robot = await Socket.connect('127.0.0.1', 5810);
      } catch (_) {
        client.destroy();
        return;
      }
      _sockets.addAll([client, robot]);
      client.listen(
        (data) {
          if (!_blackholed) robot.add(data);
        },
        onDone: robot.destroy,
        onError: (_) => robot.destroy(),
      );
      robot.listen(
        (data) {
          if (!_blackholed) client.add(data);
        },
        onDone: client.destroy,
        onError: (_) => client.destroy(),
      );
    });
  }

  void _destroyAll() {
    for (final Socket s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }

  /// The robot rebooted: connections close and new ones are refused.
  void close() {
    _refusing = true;
    _destroyAll();
  }

  /// The cable was pulled: everything goes silent, nothing is closed.
  void blackhole() => _blackholed = true;

  void restore() {
    // Silent connections are dead by now; the client has given up on them
    _destroyAll();
    _blackholed = false;
    _refusing = false;
  }
}

/// Stands in for ffmpeg: keeps a video file open while recording.
class _FakeRecorder extends RunRecorder {
  _FakeRecorder(this.log);

  final void Function(String) log;
  RandomAccessFile? _file;
  bool _isRecording = false;

  @override
  bool get isRecording => _isRecording;

  @override
  void start(Directory directory) {
    _isRecording = true;
    final String stamp = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
    _file = File('${directory.path}/screen_record_$stamp.mp4').openSync(mode: FileMode.write);
    log('recorder: start in ${directory.path.split(RegExp(r'[\\/]')).last}');
  }

  @override
  Future<void> stop() async {
    _isRecording = false;
    await Future<void>.delayed(const Duration(seconds: 1));
    _file?.closeSync();
    _file = null;
    log('recorder: stopped');
  }

  @override
  Future<void> mergeRecordings(Directory directory) async {}
}
