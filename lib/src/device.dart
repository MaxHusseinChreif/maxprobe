import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'config.dart';
import 'dns.dart';
import 'sdk.dart';
import 'verdict.dart';

/// One of the two emulators that can run side by side.
class Slot {
  Slot(this.number, [this._folder]);
  final int number;
  final String? _folder;
  String get _in => _folder ?? home;

  String get serial => 'emulator-${5578 + 2 * number}';

  /// Maestro talks to its helper on the emulator through this port of the PC.
  int get maestroPort => 7000 + number;
  File get stateFile => File(p.join(_in, 'emulator-$number.json'));
  File get lock => File(p.join(_in, 'run-$number.lock'));

  /// What [startDevice] recorded, or null when nothing was started.
  Map<String, Object?>? get state {
    try {
      final m = jsonDecode(stateFile.readAsStringSync());
      return m is Map<String, Object?> ? m : null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

final slots = [Slot(1), Slot(2)];

/// The emulator started for [app], or null.
Slot? slotOf(AppConfig app) =>
    slots.where((s) => s.state?['app'] == app.name).firstOrNull;

Device deviceFor(AppConfig app) => Device(
  slotOf(app) ??
      (throw Blocked(
        'no emulator is running for ${app.name}; run: maxprobe start',
      )),
);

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

/// Whether adb could not reach its own service on the PC. The command was then
/// never sent to the device, so sending it again is safe.
bool adbWasBusy(String error) =>
    error.contains('daemon still not running') ||
    error.contains('cannot connect to daemon');

class Device {
  Device(this.slot);
  final Slot slot;

  Future<List<int>> adbBytes(
    List<String> args, {
    int seconds = 30,
    bool check = true,
    int retries = 4,
  }) async {
    final proc = await Process.start(adbPath, ['-s', slot.serial, ...args]);
    final out = proc.stdout.fold(<int>[], (a, b) => a..addAll(b));
    final err = proc.stderr.transform(utf8.decoder).join();
    final code = await proc.exitCode.timeout(
      Duration(seconds: seconds),
      onTimeout: () {
        proc.kill(ProcessSignal.sigkill);
        throw Blocked('the emulator did not answer: ${args.take(3).join(' ')}');
      },
    );
    if (code != 0 && retries > 0 && adbWasBusy(await err)) {
      await Future<void>.delayed(const Duration(seconds: 3));
      return adbBytes(
        args,
        seconds: seconds,
        check: check,
        retries: retries - 1,
      );
    }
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

  Future<void> mustBeRunning() async {
    if (await _attached(slot)) return;
    throw Blocked('the emulator is not running; run: maxprobe start');
  }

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

Future<bool> _attached(Slot s) async =>
    '${(await Process.run(adbPath, ['devices'])).stdout}'.contains(s.serial);

/// Takes a free emulator for [app]. A record left by an emulator that is gone
/// is reused once it is too old to belong to one that is still starting.
Slot claim(AppConfig app, Set<String> attached, {List<Slot>? from}) {
  final all = from ?? slots;
  for (final s in all) {
    if (attached.contains(s.serial)) continue;
    if (s.stateFile.existsSync()) {
      final age = DateTime.now().difference(s.stateFile.lastModifiedSync());
      if (age.inMinutes < 10) continue;
      s.stateFile.deleteSync();
    }
    s.stateFile.parent.createSync(recursive: true);
    try {
      s.stateFile.createSync(exclusive: true);
    } on FileSystemException {
      continue; // Another project took it a moment ago.
    }
    s.stateFile.writeAsStringSync(
      jsonEncode({'app': app.name, 'folder': app.dir.parent.path}),
    );
    return s;
  }
  throw Blocked(
    'both emulators are in use. When one is no longer needed, run: '
    '${[for (final s in all)
      if (s.state != null) 'maxprobe stop --app "${s.state!['folder']}"'].join(' or ')}',
  );
}

Future<int> startDevice(AppConfig app) async {
  final mine = slotOf(app);
  if (mine != null) {
    if (await _attached(mine)) {
      print('the emulator is already running for ${app.name}');
      return 0;
    }
    final age = DateTime.now().difference(mine.stateFile.lastModifiedSync());
    if (age.inMinutes < 5) {
      throw Blocked('the emulator for ${app.name} is still starting');
    }
    mine.stateFile.deleteSync();
  }
  if (!avdReady) throw Blocked('no emulator yet; run: maxprobe setup');
  final slot = claim(app, {
    for (final s in slots)
      if (await _attached(s)) s.serial,
  });
  final dns = await workingDns(app.env.host);
  await Process.start(emulatorPath, [
    ...['-avd', avdName, '-read-only', '-no-snapshot', '-no-window'],
    ...['-no-audio', '-no-boot-anim', '-gpu', 'swiftshader_indirect'],
    // The emulator raises anything lower to 4 GB for this Android version.
    ...['-memory', '4096', '-port', slot.serial.split('-').last],
    if (dns != null) ...['-dns-server', dns],
  ], mode: ProcessStartMode.detached);
  print('starting the emulator; this can take a few minutes');
  final d = Device(slot);
  // Two emulators starting together need longer, and may answer late.
  final end = DateTime.now().add(const Duration(minutes: 6));
  while (DateTime.now().isBefore(end)) {
    try {
      if (await d.sh('getprop sys.boot_completed', check: false) == '1') {
        await waitUntilSettled(d);
        print('ready');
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
    var info = '';
    try {
      info = await d.sh('cat /proc/meminfo', check: false);
    } on Blocked {
      // Too busy to answer, so not settled.
    }
    final free = RegExp(r'MemFree:\s+(\d+) kB').firstMatch(info);
    final enough = free != null && int.parse(free[1]!) > 500 * 1024;
    calm = enough ? calm + 1 : 0;
    if (calm == 3) return;
    await Future<void>.delayed(pause);
  }
  print('the emulator is still short of memory, so a test may be BLOCKED');
}

/// Stops only this app's emulator. Another project's keeps running.
Future<int> stopDevice(AppConfig app) async {
  final slot = slotOf(app);
  if (slot == null) {
    print('no emulator is running for ${app.name}');
    return 0;
  }
  if (await _attached(slot)) {
    await Device(slot).adb(['emu', 'kill'], check: false);
  }
  slot.stateFile.deleteSync();
  print('stopped');
  return 0;
}

/// Turns the network on or off. When it is on, waits until the server can be
/// found, because Android needs a moment to connect.
Future<void> setNetwork(
  Device d, {
  required bool on,
  String? host,
  Duration pause = const Duration(seconds: 2),
}) async {
  if (await d.airplane(!on) == on) {
    throw Blocked('airplane mode could not be turned ${on ? 'off' : 'on'}');
  }
  if (!on) return;
  for (var i = 0; !await d.resolves(host ?? 'google.com'); i++) {
    if (i < 9) {
      await Future<void>.delayed(pause);
    } else if (host == null) {
      return;
    } else {
      throw Blocked(
        'the emulator cannot find $host; check SERVER_URL in .env. If you '
        'changed network or VPN, run maxprobe stop, then maxprobe start',
      );
    }
  }
}
