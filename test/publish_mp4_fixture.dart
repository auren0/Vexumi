import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

String mediaTool(String name) {
  if (Platform.isWindows) {
    final path = p.join(
      'native',
      'third_party',
      'ffmpeg',
      'ffmpeg-n8.1-latest-win64-lgpl-shared-8.1',
      'bin',
      '$name.exe',
    );
    if (File(path).existsSync()) return p.absolute(path);
  }
  return name;
}

Future<void> createPublishMp4(
  File file, {
  String resolution = '320x180',
  String rate = '30000/1001',
  bool audio = true,
  int minimumPayload = 0,
  bool fastStart = false,
}) async {
  final result = await Process.run(mediaTool('ffmpeg'), [
    '-hide_banner',
    '-loglevel',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    'testsrc2=size=$resolution:rate=$rate',
    if (audio) ...['-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000'],
    '-t',
    '0.4',
    '-c:v',
    'mpeg4',
    '-threads',
    '1',
    if (audio) ...['-c:a', 'aac', '-ac', '2'],
    if (fastStart) ...['-movflags', '+faststart'],
    file.path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('FFmpeg fixture failed: ${result.stderr}');
  }
  // Pad the resumable upload test with a valid ISO BMFF free-space box.
  final missing = minimumPayload - await file.length();
  if (missing > 0) {
    final size = missing + 8;
    final header = ByteData(8)
      ..setUint32(0, size)
      ..setUint32(4, 0x66726565);
    final output = file.openWrite(mode: FileMode.append);
    output.add(header.buffer.asUint8List());
    output.add(Uint8List(missing));
    await output.close();
  }
}
