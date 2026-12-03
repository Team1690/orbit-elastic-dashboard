import 'dart:io';

import 'package:ffmpeg_kit_extended_flutter/ffmpeg_kit_extended_flutter.dart';

class ScreenRecorder {
  static bool isRecording = false;

  // Completes once ffmpeg has fully finished writing the current recording
  static Future<void>? _session;

  static final RegExp _recordingPattern = RegExp(
    r'^screen_record_.*\.mp4$',
  );

  static Future<void> start(Directory outputDirectory) async {
    isRecording = true;
    final String outputPath = '${outputDirectory.path}/${_getFileName()}'
        .replaceAll('/', '\\');
    final String ffmpegCommand =
        '-y -f gdigrab -framerate 30 -i desktop -c:v mpeg4 -q:v 3 -pix_fmt yuv420p -movflags frag_keyframe+empty_moov "$outputPath"';

    final Future<void> session = FFmpegKit.executeAsync(ffmpegCommand);
    _session = session;
    await session;
  }

  /// Completes once the ffmpeg recording has been cancelled and finished.
  static Future<void> stop() async {
    isRecording = false;
    await Future<void>.delayed(const Duration(seconds: 1));
    FFmpegKitExtended.cancelAllSessions();
    try {
      await _session?.timeout(const Duration(seconds: 5));
    } catch (_) {}
    _session = null;
  }

  /// Joins the recordings in [directory] (a resumed run has one per enable)
  /// into the first one, so each run has a single video.
  static Future<void> mergeRecordings(Directory directory) async {
    if (!await directory.exists()) return;

    final List<File> recordings = [
      for (final FileSystemEntity entity in directory.listSync())
        if (entity is File && _recordingPattern.hasMatch(_nameOf(entity)))
          entity,
    ];
    if (recordings.length < 2) return;
    // File names are timestamps, so sorting by name is chronological
    recordings.sort((a, b) => _nameOf(a).compareTo(_nameOf(b)));

    final File listFile = File('${directory.path}/concat_list.txt');
    final File merged = File('${directory.path}/merged_recording.mp4');
    await listFile.writeAsString(
      recordings.map((f) => "file '${_nameOf(f)}'").join('\n'),
    );

    final FFmpegSession session = await FFmpegKit.executeAsync(
      '-y -f concat -safe 0 -i "${_windowsPath(listFile)}" -c copy "${_windowsPath(merged)}"',
    );
    await listFile.delete();

    if (!ReturnCode.isSuccess(session.getReturnCode()) ||
        !await merged.exists()) {
      print('Failed to merge recordings in ${directory.path}');
      if (await merged.exists()) await merged.delete();
      return;
    }

    for (final File recording in recordings) {
      await recording.delete();
    }
    await merged.rename(recordings.first.path);
  }

  static String _windowsPath(File file) => file.path.replaceAll('/', '\\');

  static String _nameOf(File file) => file.uri.pathSegments.last;

  static String _getFileName() {
    final DateTime now = DateTime.now();
    return 'screen_record_${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}-${now.minute.toString().padLeft(2, '0')}-${now.second.toString().padLeft(2, '0')}.mp4';
  }
}
