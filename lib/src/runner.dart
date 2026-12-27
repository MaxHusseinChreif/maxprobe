import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'apk.dart';
import 'config.dart';
import 'device.dart';
import 'maximo.dart';
import 'redact.dart';
import 'sdk.dart';
import 'verdict.dart';

/// Looks for crashes, freezes and unhandled errors in the device log.
/// Returns the first unknown problem and the ids of known ones that appeared.
({String? problem, Set<String> known}) inspectLog(
  String crashLog,
  String log,
  String package,
  List<KnownIssue> issues,
) {
  final known = <String>{};
  if (crashLog.contains(package)) {
    return (problem: 'the app crashed', known: known);
  }
  if (log.contains('ANR in $package')) {
    return (problem: 'the app stopped responding', known: known);
  }
  for (final m in RegExp(
    r'flutter.*Unhandled Exception:(.*)',
  ).allMatches(log)) {
    final ids = [
      for (final k in issues)
        if (k.pattern.hasMatch(m[1]!)) k.id,
    ];
    if (ids.isEmpty) {
      final text = m[1]!.trim();
      return (
        problem: 'unhandled error: ${text.substring(0, min(300, text.length))}',
        known: known,
      );
    }
    known.addAll(ids);
  }
  return (problem: null, known: known);
}

/// Turns what was observed into one verdict.
({Verdict verdict, String reason}) decide({
  required bool mustFail,
  required int maestroExit,
  required String maestroText,
  required String? problem,
  required Set<String> known,
  required Map<String, bool> checks,
}) {
  final assertion = maestroText.contains('Assertion is false');
  if (maestroExit != 0 && !maestroText.contains('FAILED')) {
    return (
      verdict: Verdict.blocked,
      reason: 'Maestro gave no result; see maestro.txt',
    );
  }
  if (problem != null) return (verdict: Verdict.fail, reason: problem);
  if (mustFail) {
    return maestroExit != 0 && assertion
        ? (verdict: Verdict.pass, reason: 'failed as intended')
        : (
            verdict: Verdict.fail,
            reason: 'this scenario must fail on a check, and it did not',
          );
  }
  if (maestroExit != 0) {
    return (
      verdict: Verdict.fail,
      reason: 'a screen step failed; see maestro.txt',
    );
  }
  final bad = [
    for (final c in checks.entries)
      if (!c.value) c.key,
  ];
  if (bad.isNotEmpty) {
    return (
      verdict: Verdict.fail,
      reason: 'wrong in Maximo: ${bad.join('; ')}',
    );
  }
  return known.isEmpty
      ? (verdict: Verdict.pass, reason: '')
      : (verdict: Verdict.passWithKnownIssues, reason: known.join(', '));
}

/// Maestro reads values from variables that start with MAESTRO_. Passing them
/// that way keeps passwords off the command line and out of files.
String useVariables(String flow, Iterable<String> names) =>
    names.fold(flow, (f, n) => f.replaceAll('\${$n}', '\${MAESTRO_$n}'));

Future<T> _locked<T>(Future<T> Function() body) async {
  final lock = File(p.join(home, 'run.lock'));
  if (lock.existsSync() &&
      DateTime.now().difference(lock.lastModifiedSync()).inMinutes > 15) {
    lock.deleteSync();
  }
  try {
    lock.createSync(exclusive: true);
  } on FileSystemException {
    throw Blocked('another run is using the emulator');
  }
  try {
    return await body();
  } finally {
    lock.deleteSync();
  }
}

Future<int> runScenario(
  AppConfig app,
  String name, {
  required String apk,
  required bool allowWrites,
}) async {
  final s = Scenario.load(app, name);
  if (s.writesData && !allowWrites) {
    throw Blocked(
      '$name creates real data in ${app.maximoBase!.host}; add '
      '--allow-writes if that is approved',
    );
  }
  final local = LocalSettings.forApp(app.name);
  if (s.login && (local.user == null || local.password == null)) {
    throw Blocked('set MAXPROBE_USER and MAXPROBE_PASSWORD first');
  }
  if (!maestroReady) throw Blocked('Maestro is missing; run: maxprobe setup');
  if (await apkPackage(apk) != app.package) {
    throw Blocked('this APK is not ${app.package}');
  }
  final maximo = s.verify.isEmpty ? null : Maximo.forApp(app, local);
  try {
    return await _locked(() => _run(app, s, apk, local, maximo));
  } finally {
    maximo?.close();
  }
}

Future<int> _run(
  AppConfig app,
  Scenario s,
  String apk,
  LocalSettings local,
  Maximo? maximo,
) async {
  final start = DateTime.now().toUtc();
  final stamp = start
      .toIso8601String()
      .substring(0, 19)
      .replaceAll(RegExp('[-:]'), '')
      .replaceAll('T', '-');
  final marker =
      'QA-AUTO-$stamp-${Random.secure().nextInt(0xffff).toRadixString(16)}';
  final out = Directory(p.join(app.dir.path, 'runs', '$stamp-${s.name}'))
    ..createSync(recursive: true);
  final values = {
    ...s.inputs,
    'MARKER': marker,
    if (s.login) ...{'USER': local.user!, 'PASSWORD': local.password!},
  };
  final secrets = [if (s.login) local.password!];
  final d = Device();
  final checks = <String, bool>{};
  final records = <Map<String, Object?>>[];
  ({Verdict verdict, String reason}) result;
  try {
    await guard(d, app);
    await d.adb(['uninstall', app.package], check: false);
    await d.adb(['install', apk], seconds: 180);
    await d.adb(['logcat', '-b', 'all', '-c'], check: false);
    final asked = app.online ? dnsLog.lengthSync() : 0;
    await d.sh(
      'monkey -p ${app.package} -c android.intent.category.LAUNCHER 1',
    );
    if (app.online) await _awaitServer(app, asked);

    final (code, text) = await _maestro(app, s, values, out);
    await checkStillOffline(d, app);
    File(
      p.join(out.path, 'maestro.txt'),
    ).writeAsStringSync(redact(text, secrets));
    final log = await d.adb(['logcat', '-d', '-v', 'brief'], check: false);
    final seen = inspectLog(
      await d.adb(['logcat', '-b', 'crash', '-d'], check: false),
      log,
      app.package,
      app.knownIssues,
    );
    File(p.join(out.path, 'app.log')).writeAsStringSync(
      redact(
        LineSplitter.split(log)
            .where((l) => l.contains('flutter') || l.contains(app.package))
            .join('\n'),
        secrets,
      ),
    );
    await d.screenshot(File(p.join(out.path, 'end.png')));
    if (code == 0 && maximo != null) {
      final end = DateTime.now().toUtc();
      for (final v in s.verify) {
        final rows = await maximo.find(v, values);
        checks.addAll(judge(v, rows, values, start, end));
        records.addAll(rows.map((r) => {for (final f in v.fields) f: r[f]}));
      }
    }
    result = decide(
      mustFail: s.mustFail,
      maestroExit: code,
      maestroText: text,
      problem: seen.problem,
      known: seen.known,
      checks: checks,
    );
  } on Failed catch (e) {
    result = (verdict: Verdict.fail, reason: e.message);
  } on Blocked catch (e) {
    result = (verdict: Verdict.blocked, reason: e.message);
  } finally {
    scrubDirectory(out, secrets);
  }

  final report = {
    'app': app.name,
    'scenario': s.name,
    'verdict': result.verdict.label,
    'reason': result.reason,
    'started_utc': start.toIso8601String(),
    'seconds': DateTime.now().toUtc().difference(start).inSeconds,
    'apk_sha256': '${await sha256.bind(File(apk).openRead()).first}',
    if (s.writesData) 'marker': marker,
    if (checks.isNotEmpty) 'maximo_checks': checks,
    if (records.isNotEmpty) 'maximo_records': records,
  };
  File(p.join(out.path, 'result.json')).writeAsStringSync(
    redact(const JsonEncoder.withIndent('  ').convert(report), secrets),
  );
  print(
    '${result.verdict.label}  ${app.name} ${s.name}  ${report['seconds']}s'
    '${result.reason.isEmpty ? '' : '  ${result.reason}'}',
  );
  for (final c in checks.entries) {
    print('  ${c.value ? 'ok  ' : 'FAIL'} ${c.key}');
  }
  if (s.writesData) print('  marker $marker');
  print('  ${out.path}');
  return result.verdict.exitCode;
}

/// Before any password is typed, the app itself must have asked for the
/// approved server.
Future<void> _awaitServer(AppConfig app, int from) async {
  final host = app.maximoBase!.host;
  final end = DateTime.now().add(const Duration(seconds: 60));
  while (DateTime.now().isBefore(end)) {
    if (dnsLog.readAsStringSync().substring(from).contains('ALLOW $host\n')) {
      return;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  throw Blocked('the app never contacted $host, so no login was attempted');
}

Future<(int, String)> _maestro(
  AppConfig app,
  Scenario s,
  Map<String, String> values,
  Directory out,
) async {
  final stage = Directory.systemTemp.createTempSync('maxprobe');
  try {
    for (final f in s.flow.parent.listSync().whereType<File>()) {
      if (f.path.endsWith('.flow.yaml')) {
        File(
          p.join(stage.path, p.basename(f.path)),
        ).writeAsStringSync(useVariables(f.readAsStringSync(), values.keys));
      }
    }
    final proc = await Process.start(
      java,
      [
        '-classpath',
        p.join(maestroLib, '*'),
        'maestro.cli.AppKt',
        ...['--device', serial, 'test', '--no-ansi'],
        ...['--test-output-dir', out.path, '--debug-output', out.path],
        p.join(stage.path, p.basename(s.flow.path)),
      ],
      environment: {
        ...toolEnvironment(),
        for (final v in values.entries) 'MAESTRO_${v.key}': v.value,
      },
      workingDirectory: out.path,
    );
    final a = proc.stdout.transform(const Utf8Decoder(allowMalformed: true));
    final b = proc.stderr.transform(const Utf8Decoder(allowMalformed: true));
    final texts = Future.wait([a.join(), b.join()]);
    final code = await proc.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        proc.kill(ProcessSignal.sigkill);
        throw Blocked('Maestro did not finish in 5 minutes');
      },
    );
    return (code, (await texts).join('\n'));
  } finally {
    stage.deleteSync(recursive: true);
  }
}
