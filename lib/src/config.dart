import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'verdict.dart';

/// Per-person settings and tools. Never inside a repository.
final String home =
    Platform.environment['MAXPROBE_HOME'] ??
    p.join(
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME']!,
      '.maxprobe',
    );

Map<String, Object?> _map(Object? v, String where) {
  if (v is! Map) throw Blocked('$where must be a set of key: value lines');
  return v.map((k, v) => MapEntry('$k', v));
}

Map<String, Object?> readYaml(File f) {
  if (!f.existsSync()) throw Blocked('missing file: ${f.path}');
  try {
    return _map(loadYaml(f.readAsStringSync()), f.path);
  } on YamlException catch (e) {
    throw Blocked('${f.path}: ${e.message}');
  }
}

void _onlyKeys(Map<String, Object?> m, Set<String> allowed, String where) {
  final extra = m.keys.toSet().difference(allowed);
  if (extra.isNotEmpty) {
    throw Blocked('$where: unknown setting ${extra.join(', ')}');
  }
}

String _text(Map<String, Object?> m, String key, String where) {
  final v = m[key];
  if (v is! String || v.trim().isEmpty) throw Blocked('$where: $key is needed');
  return v.trim();
}

class KnownIssue {
  KnownIssue(this.id, this.pattern);
  final String id;
  final RegExp pattern;
}

/// `.maxprobe/.env`: the server and test user this person chose. Git ignores it.
class Env {
  Env(this.file, this._values);
  final File file;
  final Map<String, String> _values;

  static Env read(File f) =>
      Env(f, f.existsSync() ? parse(f.readAsStringSync()) : const {});

  /// `NAME=value` lines. Everything after the first = is the value, so a
  /// password may contain = or #. Quotes around the whole value are optional.
  static Map<String, String> parse(String text) {
    final values = <String, String>{};
    for (final line in text.replaceFirst('\uFEFF', '').split('\n')) {
      final l = line.trim();
      final i = l.indexOf('=');
      if (l.startsWith('#') || i < 1) continue;
      var v = l.substring(i + 1).trim();
      if (v.length > 1 && (v[0] == '"' || v[0] == "'") && v.endsWith(v[0])) {
        v = v.substring(1, v.length - 1);
      }
      values[l.substring(0, i).trim()] = v;
    }
    return values;
  }

  String? _get(String name) {
    final v = _values[name] ?? '';
    return v.isEmpty ? null : v;
  }

  String _need(String name) =>
      _get(name) ??
      (throw Blocked(
        file.existsSync()
            ? 'fill in $name in ${file.path}'
            : 'missing ${file.path}; create it with: maxprobe init',
      ));

  /// The server name, or null when no server is filled in.
  String? get host => _get('SERVER_URL') == null ? null : api.host;

  /// Where Maximo is read: SERVER_URL, plus /api when it isn't there yet.
  Uri get api {
    var url = _need('SERVER_URL').replaceAll(RegExp(r'/+$'), '');
    if (!url.contains('://')) url = 'https://$url';
    if (!RegExp(r'/(api|oslc)$').hasMatch(url)) url = '$url/api';
    final u = Uri.tryParse(url);
    if (u == null || u.host.isEmpty || !u.scheme.startsWith('http')) {
      throw Blocked('SERVER_URL in ${file.path} is not a web address');
    }
    return u;
  }

  String get username => _need('USERNAME');
  String get password => _need('PASSWORD');

  /// Only newer Maximo versions need one.
  String? get apiKey => _get('API_KEY');

  /// What Maximo 7 expects in its maxauth header.
  String get maxauth => base64Encode(utf8.encode('$username:$password'));

  /// Values that must never appear in saved evidence.
  List<String> get secrets => [
    if (_get('PASSWORD') != null) password,
    if (_get('PASSWORD') != null && _get('USERNAME') != null) maxauth,
    ?apiKey,
  ];
}

/// `.maxprobe/app.yaml`, stored in the app's own repository.
class AppConfig {
  AppConfig._({
    required this.dir,
    required this.name,
    required this.package,
    required this.env,
    required this.knownIssues,
  });

  final Directory dir;
  final String name;
  final String package;

  /// This person's server and test user.
  final Env env;
  final List<KnownIssue> knownIssues;

  /// Finds `.maxprobe` in [start] or the closest parent folder.
  static AppConfig find(String start) {
    var d = Directory(p.normalize(p.absolute(start)));
    while (true) {
      final c = Directory(p.join(d.path, '.maxprobe'));
      if (File(p.join(c.path, 'app.yaml')).existsSync()) return load(c);
      if (d.parent.path == d.path) {
        throw Blocked(
          'no .maxprobe/app.yaml here. Run this inside an app folder, use '
          '--app <folder>, or create one with: maxprobe init',
        );
      }
      d = d.parent;
    }
  }

  static AppConfig load(Directory dir) {
    final m = readYaml(File(p.join(dir.path, 'app.yaml')));
    _onlyKeys(m, {'name', 'package', 'known_issues'}, 'app.yaml');
    final name = _text(m, 'name', 'app.yaml');
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(name)) {
      throw Blocked('app.yaml: name uses lowercase letters, digits and dashes');
    }
    return AppConfig._(
      dir: dir,
      name: name,
      package: _text(m, 'package', 'app.yaml'),
      env: Env.read(File(p.join(dir.path, '.env'))),
      knownIssues: [
        for (final k in (m['known_issues'] as List?) ?? const [])
          KnownIssue(
            _text(_map(k, 'known_issues'), 'id', 'known_issues'),
            RegExp(_text(_map(k, 'known_issues'), 'pattern', 'known_issues')),
          ),
      ],
    );
  }

  List<String> scenarioNames() {
    final d = Directory(p.join(dir.path, 'scenarios'));
    if (!d.existsSync()) return [];
    return [
      for (final f in d.listSync().whereType<File>())
        if (f.path.endsWith('.yaml') && !f.path.endsWith('.flow.yaml'))
          p.basenameWithoutExtension(f.path),
    ]..sort();
  }
}

/// One Maximo readback rule.
class Verify {
  Verify(
    this.object,
    this.orderBy,
    this.match,
    this.count,
    this.expect,
    this.duringRun,
  );
  final String object;
  final String orderBy;
  final Map<String, String> match;
  final int count;
  final Map<String, String> expect;
  final List<String> duringRun;

  Set<String> get fields => {...match.keys, ...expect.keys, ...duringRun};
}

/// `.maxprobe/scenarios/<name>.yaml`
class Scenario {
  Scenario._(
    this.name,
    this.description,
    this.flow,
    this.login,
    this.writesData,
    this.offline,
    this.mustFail,
    this.inputs,
    this.verify,
  );

  final String name;
  final String description;
  final File flow;
  final bool login;
  final bool writesData;

  /// Runs without a network from the start.
  final bool offline;
  final bool mustFail;
  final Map<String, String> inputs;
  final List<Verify> verify;

  static Scenario load(AppConfig app, String name) {
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(name)) {
      throw Blocked('scenario names use lowercase letters, digits and dashes');
    }
    final where = '$name.yaml';
    final m = readYaml(File(p.join(app.dir.path, 'scenarios', where)));
    _onlyKeys(m, {
      'description',
      'login',
      'writes_data',
      'offline',
      'must_fail',
      'inputs',
      'verify',
    }, where);
    bool flag(String k) {
      final v = m[k] ?? false;
      if (v is! bool) throw Blocked('$where: $k must be true or false');
      return v;
    }

    Map<String, String> strings(Object? v, String what) => v == null
        ? {}
        : _map(v, '$where: $what').map((k, v) => MapEntry(k, '$v'));

    final flow = File(p.join(app.dir.path, 'scenarios', '$name.flow.yaml'));
    if (!flow.existsSync()) throw Blocked('missing file: ${flow.path}');
    final inputs = strings(m['inputs'], 'inputs');
    for (final k in inputs.keys) {
      if (!RegExp(r'^[A-Z][A-Z0-9_]*$').hasMatch(k)) {
        throw Blocked('$where: input $k must be in CAPITALS');
      }
      if ({'MARKER', 'USER', 'PASSWORD'}.contains(k)) {
        throw Blocked('$where: $k is set by maxprobe');
      }
    }
    final verify = <Verify>[];
    for (final v in (m['verify'] as List?) ?? const []) {
      final r = _map(v, '$where: verify');
      _onlyKeys(r, {
        'object',
        'order_by',
        'match',
        'count',
        'expect',
        'during_run',
      }, '$where: verify');
      final match = strings(r['match'], 'match');
      if (match.isEmpty) throw Blocked('$where: verify needs match');
      final count = r['count'] ?? 1;
      if (count is! int) throw Blocked('$where: count must be a number');
      verify.add(
        Verify(
          _text(r, 'object', '$where: verify'),
          _text(r, 'order_by', '$where: verify'),
          match,
          count,
          strings(r['expect'], 'expect'),
          [for (final f in (r['during_run'] as List?) ?? const []) '$f'],
        ),
      );
    }
    final s = Scenario._(
      name,
      _text(m, 'description', where),
      flow,
      flag('login'),
      flag('writes_data'),
      flag('offline'),
      flag('must_fail'),
      inputs,
      verify,
    );
    final steps = flow.readAsStringSync();
    if (!s.login && steps.contains(r'${PASSWORD}')) {
      throw Blocked('$where: the flow uses a password, so set login: true');
    }
    return s;
  }
}

/// Replaces `${NAME}` with its value. An unknown name is an error.
String expand(String text, Map<String, String> values) =>
    text.replaceAllMapped(RegExp(r'\$\{(\w+)\}'), (m) {
      final v = values[m[1]];
      if (v == null) throw Blocked('no value for \${${m[1]}}');
      return v;
    });
