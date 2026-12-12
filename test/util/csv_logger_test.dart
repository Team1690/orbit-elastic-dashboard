import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:elastic_dashboard/util/csv_logger.dart';
import 'package:elastic_dashboard/util/run_folders.dart';

void main() {
  late Directory root;
  late Directory runDir;
  late CsvLogger logger;

  setUp(() {
    root = Directory.systemTemp.createTempSync('csv_logger_test_');
    runDir = Directory('${root.path}${Platform.pathSeparator}Run_01')
      ..createSync();
    logger = CsvLogger(
      runFolders: RunFolders(rootDirectory: root),
      flushInterval: const Duration(milliseconds: 50),
      nameWindow: const Duration(milliseconds: 50),
    );
  });

  tearDown(() async {
    await logger.dispose();
    root.deleteSync(recursive: true);
  });

  File file(String name) =>
      File('${runDir.path}${Platform.pathSeparator}$name.csv');

  test('log is on disk while recording, like the video', () async {
    await logger.startLog(CsvLogger.robotDefaultLogName); // robot boot
    logger.addTitles('time, x');

    logger.beginRun(runDir);
    await logger.startLog('log12'); // name sent right after the enable
    for (int i = 0; i < 50; i++) {
      logger.addLine('$i,$i,');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // Never finished (app closed / robot off): file is already there
    expect(file('log12').readAsLinesSync(), [
      'time, x',
      for (int i = 0; i < 50; i++) '$i,$i,',
    ]);
  });

  test('robot reboot mid-run keeps the rows and the name', () async {
    logger.addTitles('time');
    await logger.startLog('log12');
    logger.beginRun(runDir);
    logger.addLine('1,');
    logger.addLine('2,');

    await logger.startLog(CsvLogger.robotDefaultLogName); // reboot
    logger.addLine('3,');
    logger.setHeader('##########\nversion: V4\n'); // sent on disable
    logger.endRun();

    expect(logger.logName, 'log12');
    expect(file('log12').readAsLinesSync(), [
      '##########',
      'version: V4',
      'time',
      '1,',
      '2,',
      '3,',
    ]);
  });

  test('a later name in the same run does not rename it', () async {
    await logger.startLog('17.03');
    logger.beginRun(runDir);
    logger.addLine('1,');
    await Future<void>.delayed(const Duration(milliseconds: 100));

    await logger.startLog('17.04'); // re-enable sends a new time name
    logger.addLine('2,');
    logger.endRun();

    expect(logger.logName, '17.03');
    expect(file('17.03').readAsLinesSync(), ['1,', '2,']);
  });

  test('a resumed run keeps its rows in the same file', () async {
    await logger.startLog('17.03');
    logger.beginRun(runDir);
    logger.addLine('1,');
    logger.endRun();
    logger.addLine('disabled,'); // between runs: dropped

    logger.resumeRun(runDir);
    await logger.startLog('17.05');
    logger.addLine('2,');
    logger.endRun();

    expect(file('17.03').readAsLinesSync(), ['1,', '2,']);
  });

  test('a run with no rows still gets a log file next to the video', () async {
    logger.addTitles('time');
    await logger.startLog('11.55');
    logger.beginRun(runDir);
    expect(file('11.55').existsSync(), isTrue); // created with the recording
    logger.setHeader('##########\n');
    logger.endRun();

    expect(file('11.55').readAsLinesSync(), ['##########', 'time']);
  });

  test('the row sent with the enable is kept', () async {
    logger.addTitles('time');
    await logger.startLog('11.55');
    logger.addLine('0.0018,'); // arrives just before the run starts
    logger.beginRun(runDir);
    logger.endRun();

    expect(file('11.55').readAsLinesSync(), ['time', '0.0018,']);
  });

  test('an old row from before the enable is not kept', () async {
    logger.addLine('stale,');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    logger.beginRun(runDir);
    logger.endRun();

    expect(file('log').readAsLinesSync(), isEmpty);
  });
}
