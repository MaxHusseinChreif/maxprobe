import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'verdict.dart';

const avdName = 'maxprobe';
const maestroVersion = '2.14.0';
const _maestroSha =
    '8ec4d45b57d8fe1cabac5063fba93fe8badd1b0768a01918be2c192b28b96500';
final _maestroUrl = Uri.parse(
  'https://github.com/mobile-dev-inc/maestro/releases/download/'
  'cli-$maestroVersion/maestro.zip',
);

final _exe = Platform.isWindows ? '.exe' : '';

/// The Android SDK folder, or null when there is none.
String? findSdk() {
  final e = Platform.environment;
  for (final d in [
    e['ANDROID_HOME'],
    e['ANDROID_SDK_ROOT'],
    if (e['LOCALAPPDATA'] != null) p.join(e['LOCALAPPDATA']!, 'Android', 'Sdk'),
    if (e['HOME'] != null) p.join(e['HOME']!, 'Android', 'Sdk'),
    if (e['HOME'] != null) p.join(e['HOME']!, 'Library', 'Android', 'sdk'),
  ]) {
    if (d != null && Directory(p.join(d, 'platform-tools')).existsSync()) {
      return d;
    }
  }
  return null;
}

String get sdk =>
    findSdk() ?? (throw Blocked('Android SDK not found; set ANDROID_HOME'));
String get adbPath => p.join(sdk, 'platform-tools', 'adb$_exe');
String get emulatorPath => p.join(sdk, 'emulator', 'emulator$_exe');

/// A program from the newest installed Android build-tools.
String buildTool(String relative) {
  final d = Directory(p.join(sdk, 'build-tools'));
  final all = d.existsSync()
      ? (d.listSync().whereType<Directory>().map((d) => d.path).toList()
          ..sort())
      : <String>[];
  if (all.isEmpty) throw Blocked('no Android build-tools installed');
  return p.join(all.last, relative);
}

String get aapt2 => buildTool('aapt2$_exe');
String get apksignerJar => buildTool(p.join('lib', 'apksigner.jar'));

String get java {
  final h = Platform.environment['JAVA_HOME'];
  final f = h == null ? null : File(p.join(h, 'bin', 'java$_exe'));
  return f != null && f.existsSync() ? f.path : 'java';
}

/// Java's local sockets break when the temp folder has a short name such as
/// NAME~1, so they get their own folder. Tool telemetry is off.
Map<String, String> toolEnvironment() {
  final tmp = Directory(p.join(home, 'tmp'))..createSync(recursive: true);
  return {
    'MAESTRO_CLI_NO_ANALYTICS': '1',
    'MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED': 'true',
    'JAVA_TOOL_OPTIONS':
        '"-Djdk.net.unixdomain.tmpdir=${tmp.path.replaceAll(r'\', '/')}"',
  };
}

final String maestroDir = p.join(home, 'tools', 'maestro-$maestroVersion');
String get maestroLib => p.join(maestroDir, 'maestro', 'lib');
bool get maestroReady => File(p.join(maestroDir, '.complete')).existsSync();

bool get avdReady => File(
  p.join(
    Platform.environment['ANDROID_AVD_HOME'] ??
        p.join(_userHome, '.android', 'avd'),
    '$avdName.ini',
  ),
).existsSync();

String get _userHome =>
    Platform.environment['USERPROFILE'] ?? Platform.environment['HOME']!;

/// Installed x86_64 emulator images as sdkmanager names, newest last.
List<String> images() {
  final root = Directory(p.join(sdk, 'system-images'));
  if (!root.existsSync()) return [];
  double api(String n) =>
      double.tryParse(RegExp(r'android-([\d.]+)').firstMatch(n)?[1] ?? '') ?? 0;
  return [
    for (final a in root.listSync().whereType<Directory>())
      for (final t in a.listSync().whereType<Directory>())
        if (Directory(p.join(t.path, 'x86_64')).existsSync())
          'system-images;${p.basename(a.path)};${p.basename(t.path)};x86_64',
  ]..sort((a, b) => api(a).compareTo(api(b)));
}

Future<String> _sha(File f) async => '${await sha256.bind(f.openRead()).first}';

Future<void> _installMaestro() async {
  final zip = File(p.join(home, 'downloads', 'maestro-$maestroVersion.zip'));
  zip.parent.createSync(recursive: true);
  if (!zip.existsSync() || await _sha(zip) != _maestroSha) {
    final part = File('${zip.path}.part');
    final client = HttpClient();
    try {
      final have = part.existsSync() ? part.lengthSync() : 0;
      final req = await client.getUrl(_maestroUrl);
      if (have > 0) req.headers.set('Range', 'bytes=$have-');
      final res = await req.close();
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw Blocked('Maestro download returned ${res.statusCode}');
      }
      final resume = res.statusCode == 206;
      final total = res.contentLength + (resume ? have : 0);
      var done = resume ? have : 0, shown = -1;
      final sink = part.openWrite(
        mode: resume ? FileMode.append : FileMode.write,
      );
      await sink.addStream(
        res.map((b) {
          done += b.length;
          final pct = total > 0 ? done * 100 ~/ total : 0;
          if (pct >= shown + 5) {
            shown = pct;
            print('  Maestro $pct% of ${total ~/ 1000000} MB');
          }
          return b;
        }),
      );
      await sink.close();
    } on IOException catch (e) {
      throw Blocked('download stopped; run setup again to continue it ($e)');
    } finally {
      client.close(force: true);
    }
    if (await _sha(part) != _maestroSha) {
      part.deleteSync();
      throw Blocked('the Maestro download failed its checksum');
    }
    if (zip.existsSync()) zip.deleteSync();
    part.renameSync(zip.path);
  }
  print('  checksum verified, unpacking');
  await extractFileToDisk(zip.path, maestroDir);
  File(p.join(maestroDir, '.complete')).writeAsStringSync(_maestroSha);
}

Future<void> _createAvd() async {
  final found = images();
  if (found.isEmpty) {
    throw Blocked(
      'no x86_64 emulator image. In Android Studio open SDK Manager and '
      'install a Google Play x86_64 system image, then run setup again',
    );
  }
  final tools = p.join(sdk, 'cmdline-tools', 'latest');
  if (!Directory(tools).existsSync()) {
    throw Blocked(
      'install "Android SDK Command-line Tools (latest)" in Android '
      "Studio's SDK Manager, then run setup again",
    );
  }
  // Called through Java because .bat files split arguments at semicolons.
  final proc = await Process.start(java, [
    '-Dcom.android.sdkmanager.toolsdir=$tools',
    '-classpath',
    p.join(tools, 'lib', 'avdmanager-classpath.jar'),
    'com.android.sdklib.tool.AvdManagerCli',
    'create',
    'avd',
    '--name',
    avdName,
    '--package',
    found.last,
    '--device',
    'pixel_8',
  ], environment: toolEnvironment());
  proc.stdin.writeln('no');
  await proc.stdin.close();
  final out = proc.stdout.transform(utf8.decoder).join();
  final err = await proc.stderr.transform(utf8.decoder).join();
  await out;
  await proc.exitCode;
  if (!avdReady) throw Blocked('could not create the emulator: $err');
  print('  created "$avdName" from ${found.last}');
}

Future<int> setup() async {
  Directory(home).createSync(recursive: true);
  print('Settings and tools folder: $home');
  if (maestroReady) {
    print('ok    Maestro $maestroVersion');
  } else {
    print('Installing Maestro $maestroVersion');
    await _installMaestro();
  }
  if (avdReady) {
    print('ok    emulator "$avdName"');
  } else {
    print('Creating the test emulator');
    await _createAvd();
  }
  return doctor();
}

Future<int> doctor() async {
  var ok = true;
  void line(bool good, String name, String fix) {
    print(good ? 'ok      $name' : 'MISSING $name: $fix');
    ok &= good;
  }

  final s = findSdk();
  line(s != null, 'Android SDK', 'install Android Studio or set ANDROID_HOME');
  if (s != null) {
    line(File(emulatorPath).existsSync(), 'Android emulator', 'SDK Manager');
    line(
      Directory(p.join(s, 'build-tools')).existsSync(),
      'Android build-tools',
      'SDK Manager',
    );
  }
  var major = 0;
  try {
    final r = await Process.run(java, ['-version']);
    final m = RegExp(r'version "(\d+)').firstMatch('${r.stderr}${r.stdout}');
    major = int.tryParse(m?[1] ?? '') ?? 0;
  } on ProcessException {
    // Reported on the next line.
  }
  line(major >= 17, 'Java 17 or newer', 'install it or set JAVA_HOME');
  line(maestroReady, 'Maestro $maestroVersion', 'run: maxprobe setup');
  line(avdReady, 'emulator "$avdName"', 'run: maxprobe setup');
  return ok ? 0 : 2;
}
