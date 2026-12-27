import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'config.dart';
import 'sdk.dart';
import 'verdict.dart';

const serial = 'emulator-5580';
final File _stateFile = File(p.join(home, 'emulator.json'));
final File dnsLog = File(p.join(home, 'dns.log'));

class Node {
  Node(this.labels, this.id, this.type, this.clickable, this.x, this.y);
  final List<String> labels;
  final String id;
  final String type;
  final bool clickable;
  final int x;
  final int y;
}

List<Node> parseScreen(String xml) => [
  for (final n in XmlDocument.parse(xml).findAllElements('node'))
    () {
      String a(String k) => n.getAttribute(k) ?? '';
      final b = [
        for (final m in RegExp(r'-?\d+').allMatches(a('bounds')))
          int.parse(m[0]!),
      ];
      return Node(
        [
          for (final k in ['text', 'content-desc', 'hint'])
            if (a(k).isNotEmpty) a(k),
        ],
        a('resource-id'),
        a('class').split('.').last,
        a('clickable') == 'true',
        (b[0] + b[2]) ~/ 2,
        (b[1] + b[3]) ~/ 2,
      );
    }(),
];

/// An exact label wins over a partial one. Two different matches is an error,
/// never a guess.
Node? matchNode(List<Node> nodes, String target) {
  final t = target.toLowerCase();
  for (final rule in <bool Function(Node)>[
    (n) => n.id.isNotEmpty && n.id.toLowerCase().split('/').last == t,
    (n) => n.labels.any((l) => l.toLowerCase().split('\n').contains(t)),
    (n) => n.labels.any((l) => l.toLowerCase().contains(t)),
  ]) {
    var hits = nodes.where(rule).toList();
    if (hits.isEmpty) continue;
    final clickable = hits.where((n) => n.clickable).toList();
    if (clickable.isNotEmpty) hits = clickable;
    if (hits.map((n) => (n.x, n.y)).toSet().length > 1) {
      throw Failed('"$target" matches ${hits.length} things on screen');
    }
    return hits.first;
  }
  return null;
}

class Device {
  Future<List<int>> adbBytes(
    List<String> args, {
    int seconds = 30,
    bool check = true,
  }) async {
    final proc = await Process.start(adbPath, ['-s', serial, ...args]);
    final out = proc.stdout.fold(<int>[], (a, b) => a..addAll(b));
    final err = proc.stderr.transform(utf8.decoder).join();
    final code = await proc.exitCode.timeout(
      Duration(seconds: seconds),
      onTimeout: () {
        proc.kill(ProcessSignal.sigkill);
        throw Blocked('the emulator did not answer: ${args.take(3).join(' ')}');
      },
    );
    if (check && code != 0) {
      throw Blocked('adb ${args.take(2).join(' ')}: ${(await err).trim()}');
    }
    return out;
  }

  Future<String> adb(
    List<String> args, {
    int seconds = 30,
    bool check = true,
  }) async => utf8
      .decode(
        await adbBytes(args, seconds: seconds, check: check),
        allowMalformed: true,
      )
      .trim();

  Future<String> sh(String cmd, {bool check = true}) =>
      adb(['shell', cmd], check: check);

  Future<bool> airplane([bool? on]) async {
    if (on != null) {
      await sh('cmd connectivity airplane-mode ${on ? 'enable' : 'disable'}');
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return await sh('cmd connectivity airplane-mode') == 'enabled';
  }

  Future<bool> pings(String address) async => (await sh(
    'ping -c1 -W2 $address 2>&1',
    check: false,
  )).contains('1 received');

  Future<bool> resolves(String name) async =>
      (await sh('ping -c1 -W2 $name 2>&1', check: false)).startsWith('PING');

  Future<String> screenXml() async {
    for (var i = 0; i < 3; i++) {
      await sh(
        'rm -f /sdcard/mxp.xml; uiautomator dump /sdcard/mxp.xml',
        check: false,
      );
      final x = await adb(['exec-out', 'cat /sdcard/mxp.xml'], check: false);
      if (x.startsWith('<?xml')) return x;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw Blocked('could not read the screen');
  }

  Future<void> screenshot(File f) async =>
      f.writeAsBytesSync(await adbBytes(['exec-out', 'screencap -p']));
}

/// Emulator running right now, as recorded by [startDevice].
Map<String, Object?>? _state() {
  if (!_stateFile.existsSync()) return null;
  return jsonDecode(_stateFile.readAsStringSync()) as Map<String, Object?>;
}

Future<bool> _attached() async =>
    '${(await Process.run(adbPath, ['devices'])).stdout}'.contains(serial);

/// How to start this same program again.
List<String> _self() {
  final exe = Platform.resolvedExecutable;
  return p.basenameWithoutExtension(exe).toLowerCase() == 'dart'
      ? [exe, Platform.script.toFilePath()]
      : [exe];
}

Future<int> startDevice(AppConfig app) async {
  if (await _attached()) {
    if (_state()?['app'] == app.name) {
      print('the emulator is already running for ${app.name}');
      return 0;
    }
    throw Blocked(
      'the emulator is running for another app; run: maxprobe stop',
    );
  }
  if (!avdReady) throw Blocked('no emulator yet; run: maxprobe setup');
  _stateFile.parent.createSync(recursive: true);
  _stateFile.writeAsStringSync(
    jsonEncode({'app': app.name, 'hosts': app.allowedHosts}),
  );
  // An offline app gets the filter too, with no servers allowed. It then finds
  // nothing even if something turns the network on.
  dnsLog.writeAsStringSync('');
  final me = _self();
  await Process.start(me.first, [
    ...me.skip(1),
    '_dns',
    ...app.allowedHosts,
  ], mode: ProcessStartMode.detached);
  for (var i = 0; !dnsLog.readAsStringSync().contains('ready'); i++) {
    if (i > 40) {
      _stateFile.deleteSync();
      throw Blocked('the network filter did not start; is port 53 in use?');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  await Process.start(emulatorPath, [
    ...['-avd', avdName, '-read-only', '-no-snapshot', '-no-window'],
    ...['-no-audio', '-no-boot-anim', '-gpu', 'swiftshader_indirect'],
    // The emulator raises anything lower to 4 GB for this Android version.
    ...['-memory', '4096', '-port', serial.split('-').last],
    ...['-dns-server', '127.0.0.1'],
  ], mode: ProcessStartMode.detached);
  print('starting the emulator; this can take a few minutes');
  final d = Device();
  final end = DateTime.now().add(const Duration(minutes: 4));
  while (DateTime.now().isBefore(end)) {
    try {
      if (await d.sh('getprop sys.boot_completed', check: false) == '1') {
        await d.airplane(true);
        await waitUntilSettled(d);
        print('ready, network off');
        return 0;
      }
    } on Blocked {
      // Still booting.
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  throw Blocked('the emulator did not start; close other programs and retry');
}

/// After a boot, Google's apps all start at once and use up the memory. Android
/// then kills other apps, sometimes Maestro's helper, so tests wait it out.
Future<void> waitUntilSettled(
  Device d, {
  Duration pause = const Duration(seconds: 5),
  int tries = 48,
}) async {
  print('Android is up; waiting for its own apps to finish starting');
  for (var i = 0, calm = 0; i < tries; i++) {
    final info = await d.sh('cat /proc/meminfo', check: false);
    final free = RegExp(r'MemFree:\s+(\d+) kB').firstMatch(info);
    final enough = free != null && int.parse(free[1]!) > 500 * 1024;
    calm = enough ? calm + 1 : 0;
    if (calm == 3) return;
    await Future<void>.delayed(pause);
  }
  print('the emulator is still short of memory, so a test may be BLOCKED');
}

Future<int> stopDevice() async {
  if (await _attached()) {
    if (_state() == null) {
      throw Blocked('$serial was not started by maxprobe, so it is left alone');
    }
    await Device().adb(['emu', 'kill'], check: false);
  }
  // The network filter exits by itself when this file is gone.
  if (_stateFile.existsSync()) _stateFile.deleteSync();
  print('stopped');
  return 0;
}

/// Ends the network filter once the emulator is stopped.
void exitWhenStopped() => Timer.periodic(const Duration(seconds: 2), (_) {
  if (!_stateFile.existsSync()) exit(0);
});

/// Makes sure the device can reach only what the app is allowed to reach.
/// There is no way to skip this.
Future<void> guard(Device d, AppConfig app) async {
  final s = _state();
  if (!await _attached() || s == null) {
    throw Blocked('the emulator is not running; run: maxprobe start');
  }
  if (s['app'] != app.name || '${s['hosts']}' != '${app.allowedHosts}') {
    throw Blocked(
      'the emulator was started with other settings; run: maxprobe stop, '
      'then maxprobe start',
    );
  }
  await checkNetwork(d, app);
}

/// An offline run counts only if the network was still off when it ended.
Future<void> checkStillOffline(Device d, AppConfig app) async {
  if (app.online || await d.airplane()) return;
  await d.airplane(true);
  throw Blocked('the network was turned on during an offline test');
}

/// The network half of [guard].
Future<void> checkNetwork(
  Device d,
  AppConfig app, {
  Duration pause = const Duration(seconds: 2),
}) async {
  if (!app.online) {
    if (!await d.airplane(true) || await d.pings('8.8.8.8')) {
      throw Blocked('this app is offline only, but the device has a network');
    }
    return;
  }
  await d.airplane(false);
  final host = app.maximoBase!.host;
  for (var i = 0; !await d.resolves(host); i++) {
    if (i == 9) throw Blocked('$host cannot be found from the device');
    await Future<void>.delayed(pause);
  }
  if (await d.resolves('example.com')) {
    await d.airplane(true);
    throw Blocked('the network filter is not working');
  }
}
