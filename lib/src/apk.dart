import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';

import 'sdk.dart';
import 'verdict.dart';

Future<String> _badging(String apk) async {
  if (!File(apk).existsSync()) throw Blocked('APK not found: $apk');
  final r = await Process.run(aapt2, [
    'dump',
    'badging',
    apk,
  ], stdoutEncoding: utf8);
  if (r.exitCode != 0) throw Blocked('not a readable APK: $apk');
  return '${r.stdout}';
}

Future<String> apkPackage(String apk) async =>
    RegExp(r"^package: name='([^']+)'").firstMatch(await _badging(apk))![1]!;

/// Smallest load alignment of a 64-bit little-endian ELF library.
int loadAlignment(Uint8List lib) {
  final b = ByteData.sublistView(lib);
  final start = b.getUint64(32, Endian.little);
  final size = b.getUint16(54, Endian.little);
  final n = b.getUint16(56, Endian.little);
  var least = 1 << 62;
  for (var i = 0; i < n; i++) {
    final at = start + i * size;
    if (b.getUint32(at, Endian.little) != 1) continue;
    final a = b.getUint64(at + 48, Endian.little);
    if (a < least) least = a;
  }
  return least;
}

/// Checks that need no device. Returns the exit code.
Future<int> checkApk(String apk, {required bool release}) async {
  var bad = false;
  void check(bool ok, String name, [String detail = '']) {
    bad |= !ok;
    print('${ok ? 'ok  ' : 'FAIL'} $name${detail.isEmpty ? '' : ': $detail'}');
  }

  final badging = await _badging(apk);
  print(LineSplitter.split(badging).first.split(' platformBuild').first);
  final debuggable = badging.contains('application-debuggable');
  final input = InputFileStream(apk);
  final libs = {
    for (final f in ZipDecoder().decodeStream(input).files)
      if (f.name.startsWith('lib/') && f.name.endsWith('.so')) f.name: f,
  };
  final missing = [
    for (final l in ['libflutter.so', if (!debuggable) 'libapp.so'])
      if (!libs.containsKey('lib/arm64-v8a/$l')) l,
  ];
  check(
    missing.isEmpty,
    'runs on arm64 phones',
    missing.isEmpty ? '' : 'missing ${missing.join(', ')}',
  );
  final small = [
    for (final e in libs.entries)
      if (e.key.contains('arm64-v8a') || e.key.contains('x86_64'))
        if (loadAlignment(e.value.readBytes()!) < 0x4000) e.key,
  ];
  input.closeSync();
  check(small.isEmpty, 'native libraries aligned to 16 KB', small.join(', '));
  if (release) check(!debuggable, 'not debuggable');
  final certs =
      '${(await Process.run(java, ['-jar', apksignerJar, 'verify', '--print-certs', apk])).stdout}';
  final sha = RegExp(r'certificate SHA-256 digest: (\w+)').firstMatch(certs);
  check(
    sha != null,
    'signature verifies',
    sha == null ? '' : '${sha[1]!.substring(0, 16)}...',
  );
  if (release) {
    check(!certs.contains('CN=Android Debug'), 'not signed with the debug key');
  }
  print(bad ? 'FAIL' : 'PASS');
  return bad ? 1 : 0;
}
