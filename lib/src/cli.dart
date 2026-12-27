import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'apk.dart';
import 'config.dart';
import 'device.dart';
import 'maximo.dart';
import 'runner.dart';
import 'sdk.dart';
import 'templates.dart';
import 'verdict.dart';

const usage = '''
maxprobe: test Flutter apps on an emulator and check the result in Maximo.

This PC
  setup                         install Maestro and create the test emulator
  doctor                        show what is missing
  skill                         teach Claude Code and Codex to use maxprobe

An app (run inside its folder, or add --app <folder>)
  init --name N --package P     create .maxprobe/ and its .env file
  init                          add your own .env to an app that has .maxprobe/
  list                          show and check the saved scenarios
  start | stop                  start or stop the emulator for this app
  run <scenario> --apk <file>   run a scenario
  check-apk <file> [--release]  check an APK without a device

Exploring (inside the app's folder too)
  open --apk <file> [--offline] install and start the app
  screen                        list what is on screen
  tap <label>                   press something, then list the screen
  maximo <path> [name=value]... read from Maximo

Exit codes: 0 passed, 1 failed, 2 could not run.
''';

Future<int> runCli(List<String> args) async {
  final parser = ArgParser()
    ..addOption('app')
    ..addOption('apk')
    ..addOption('name')
    ..addOption('package')
    ..addFlag('release', negatable: false)
    ..addFlag('offline', negatable: false)
    ..addFlag('help', abbr: 'h', negatable: false);
  try {
    final o = parser.parse(args);
    if (o.flag('help') || o.rest.isEmpty) {
      print(usage);
      return o.flag('help') ? 0 : 2;
    }
    return await _command(o.rest.first, o.rest.skip(1).toList(), o);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$usage');
    return 2;
  } on Failed catch (e) {
    print('FAIL  $e');
    return 1;
  } on Blocked catch (e) {
    print('BLOCKED  $e');
    return 2;
  } on ProcessException catch (e) {
    print('BLOCKED  could not start ${e.executable}; run: maxprobe doctor');
    return 2;
  }
}

Future<int> _command(String cmd, List<String> rest, ArgResults o) async {
  AppConfig app() => AppConfig.find(o.option('app') ?? '.');
  String need(String option) =>
      o.option(option) ?? (throw FormatException('--$option is needed'));
  String arg(String what) =>
      rest.isEmpty ? throw FormatException('$cmd needs $what') : rest.first;

  switch (cmd) {
    case 'setup':
      return setup();
    case 'doctor':
      return doctor();
    case 'skill':
      return _installSkill();
    case 'init':
      return _init(o.option('app') ?? '.', need);
    case 'list':
      final a = app();
      print('${a.name}: ${a.env.host ?? 'no server filled in'}');
      var bad = false;
      for (final n in a.scenarioNames()) {
        try {
          final s = Scenario.load(a, n);
          print('  $n${s.writesData ? ' (saves data)' : ''}: ${s.description}');
        } on Blocked catch (e) {
          bad = true;
          print('  $n: INVALID, $e');
        }
      }
      return bad ? 2 : 0;
    case 'start':
      return startDevice(app());
    case 'stop':
      return stopDevice(app());
    case 'run':
      return runScenario(
        app(),
        arg('a scenario name'),
        apk: File(need('apk')).absolute.path,
      );
    case 'check-apk':
      return checkApk(arg('an APK file'), release: o.flag('release'));
    case 'open':
      final a = app();
      final apk = need('apk');
      if (await apkPackage(apk) != a.package) {
        throw Blocked('this APK is not ${a.package}');
      }
      final d = deviceFor(a);
      await d.mustBeRunning();
      await setNetwork(d, on: !o.flag('offline'), host: a.env.host);
      await d.adb(['install', '-r', apk], seconds: 180);
      await d.sh(
        'monkey -p ${a.package} -c android.intent.category.LAUNCHER 1',
      );
      await Future<void>.delayed(const Duration(seconds: 8));
      return _screen(d);
    case 'screen':
      return _screen(deviceFor(app()));
    case 'tap':
      final d = deviceFor(app());
      final label = arg('a label');
      final n = matchNode(parseScreen(await d.screenXml()), label);
      if (n == null) throw Failed('"$label" is not on screen');
      await d.sh('input tap ${n.x} ${n.y}');
      await Future<void>.delayed(const Duration(seconds: 2));
      return _screen(d);
    case 'maximo':
      final a = app();
      final m = Maximo.forApp(a);
      try {
        final (status, body) = await m.get(arg('a path such as os/mxapisr'), {
          'lean': '1',
          ...parseQuery(rest.skip(1)),
        });
        final text = const JsonEncoder.withIndent(' ').convert(body);
        print('$status ${text.length > 8000 ? text.substring(0, 8000) : text}');
        if (status == 401 || status == 403) throw Blocked(m.refused(status));
        return status == 200 ? 0 : 1;
      } finally {
        m.close();
      }
    default:
      throw FormatException('unknown command: $cmd');
  }
}

/// Each value is its own argument, because Windows treats & as a new command.
Map<String, String> parseQuery(Iterable<String> args) {
  final query = <String, String>{};
  for (final a in args) {
    final i = a.indexOf('=');
    if (i < 1) throw FormatException('"$a" is not name=value');
    query[a.substring(0, i)] = a.substring(i + 1);
  }
  return query;
}

Future<int> _screen(Device d) async {
  for (final n in parseScreen(await d.screenXml())) {
    if (n.labels.isEmpty && !n.clickable) continue;
    print('${n.clickable ? '*' : ' '} ${n.type}: ${n.labels.join(' | ')}');
  }
  return 0;
}

int _init(String folder, String Function(String) need) {
  final d = Directory(p.normalize(p.absolute(folder, '.maxprobe')));
  final env = File(p.join(d.path, '.env'));
  final ignore = File(p.join(d.path, '.gitignore'));
  if (File(p.join(d.path, 'app.yaml')).existsSync()) {
    if (env.existsSync()) throw Blocked('${env.path} already exists');
    // The password must never reach Git, also in apps set up before .env.
    final lines = ignore.existsSync() ? ignore.readAsLinesSync() : <String>[];
    if (!lines.contains('.env')) {
      ignore.writeAsStringSync('${[...lines, '.env'].join('\n')}\n');
    }
    env.writeAsStringSync(envFile);
    print('created ${env.path}\nnext: fill it in');
    return 0;
  }
  final name = need('name');
  final package = need('package');
  if (!RegExp(r'^[a-z0-9-]+$').hasMatch(name)) {
    throw FormatException('use lowercase letters, digits and dashes in --name');
  }
  final files = {
    'app.yaml': appYaml(name, package),
    '.gitignore': 'runs/\n.env\n',
    '.env': envFile,
    'scenarios/first-launch.yaml': firstScenario,
    'scenarios/first-launch.flow.yaml': firstFlow(package),
  };
  for (final f in files.entries) {
    File(p.join(d.path, f.key))
      ..createSync(recursive: true)
      ..writeAsStringSync(f.value);
  }
  print(
    'created ${d.path}\nnext: fill in ${env.path}, then edit '
    'scenarios/first-launch',
  );
  return 0;
}

int _installSkill() {
  final user =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME']!;
  for (final agent in ['.claude', '.agents']) {
    final f = File(p.join(user, agent, 'skills', 'maxprobe', 'SKILL.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync(skill);
    print('wrote ${f.path}');
  }
  return 0;
}
