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

final _production = RegExp('prod|prd', caseSensitive: false);
final _testLabel = RegExp(
  r'(^|[.-])(dev|test|uat|qa|sit|staging|sandbox)([.-]|$)',
  caseSensitive: false,
);
final _hostname = RegExp(r'^(?=.*[a-z])[a-z0-9-]+(\.[a-z0-9-]+)+$');

bool looksLikeProduction(String host) => _production.hasMatch(host);
bool looksLikeTestServer(String host) =>
    _testLabel.hasMatch(host) && !looksLikeProduction(host);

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

/// Whether a Maestro flow has a step that could turn the network on.
bool turnsNetworkOn(Object? step) => switch (step) {
  Map() => step.entries.any(
    (e) =>
        e.key == 'toggleAirplaneMode' ||
        (e.key == 'setAirplaneMode' && e.value != 'enabled') ||
        turnsNetworkOn(e.value),
  ),
  List() => step.any(turnsNetworkOn),
  _ => step == 'toggleAirplaneMode',
};

/// One flow can run another, so an offline app's flows are all checked.
void _requireOfflineFlows(Directory scenarios) {
  for (final f in scenarios.listSync().whereType<File>()) {
    if (!f.path.endsWith('.flow.yaml')) continue;
    final name = p.basename(f.path);
    try {
      if (loadYamlStream(f.readAsStringSync()).any(turnsNetworkOn)) {
        throw Blocked('$name: an offline app cannot turn the network on');
      }
    } on YamlException catch (e) {
      throw Blocked('$name: ${e.message}');
    }
  }
}

class KnownIssue {
  KnownIssue(this.id, this.pattern);
  final String id;
  final RegExp pattern;
}

/// `.maxprobe/app.yaml`, stored in the app's own repository.
class AppConfig {
  AppConfig._({
    required this.dir,
    required this.name,
    required this.package,
    required this.online,
    required this.allowedHosts,
    required this.maximoBase,
    required this.knownIssues,
  });

  final Directory dir;
  final String name;
  final String package;
  final bool online;
  final List<String> allowedHosts;
  final Uri? maximoBase;
  final List<KnownIssue> knownIssues;

  /// Finds `.maxprobe` in [start] or the closest parent folder.
  static AppConfig find(String start) {
    var d = Directory(start).absolute;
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
    _onlyKeys(m, {
      'name',
      'package',
      'network',
      'allowed_hosts',
      'maximo',
      'known_issues',
    }, 'app.yaml');
    final network = _text(m, 'network', 'app.yaml');
    if (network != 'offline' && network != 'allowlist') {
      throw Blocked('app.yaml: network must be offline or allowlist');
    }
    final hosts = [
      for (final h in (m['allowed_hosts'] as List?) ?? const []) '$h',
    ];
    for (final h in hosts) {
      if (!_hostname.hasMatch(h)) {
        throw Blocked('app.yaml: "$h" is not a plain lowercase server name');
      }
      if (looksLikeProduction(h)) {
        throw Blocked('app.yaml: "$h" looks like production');
      }
    }
    Uri? base;
    if (m['maximo'] != null) {
      final mx = _map(m['maximo'], 'app.yaml: maximo');
      _onlyKeys(mx, {'base'}, 'app.yaml: maximo');
      base = Uri.tryParse(_text(mx, 'base', 'app.yaml: maximo'));
      if (base == null || base.scheme != 'https' || base.userInfo.isNotEmpty) {
        throw Blocked('app.yaml: maximo base must be a plain https address');
      }
      if (!hosts.contains(base.host)) {
        throw Blocked('app.yaml: ${base.host} is not in allowed_hosts');
      }
      if (!looksLikeTestServer(base.host)) {
        throw Blocked(
          'app.yaml: ${base.host} has no dev, test, uat, qa, sit, staging or '
          'sandbox label, so it is not treated as a test server',
        );
      }
    }
    if (network == 'offline' && (hosts.isNotEmpty || base != null)) {
      throw Blocked('app.yaml: an offline app cannot list servers');
    }
    if (network == 'allowlist' && base == null) {
      throw Blocked('app.yaml: an allowlist app needs maximo base');
    }
    return AppConfig._(
      dir: dir,
      name: _text(m, 'name', 'app.yaml'),
      package: _text(m, 'package', 'app.yaml'),
      online: network == 'allowlist',
      allowedHosts: hosts,
      maximoBase: base,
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
    this.mustFail,
    this.inputs,
    this.verify,
  );

  final String name;
  final String description;
  final File flow;
  final bool login;
  final bool writesData;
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
      flag('must_fail'),
      inputs,
      verify,
    );
    final steps = flow.readAsStringSync();
    if (!app.online && (s.login || s.writesData || verify.isNotEmpty)) {
      throw Blocked('$where: an offline app cannot log in, write or verify');
    }
    if (!app.online) _requireOfflineFlows(flow.parent);
    if (s.writesData && !steps.contains(r'${MARKER}')) {
      throw Blocked('$where: a scenario that writes must type \${MARKER}');
    }
    if (s.writesData && verify.isEmpty) {
      throw Blocked('$where: a scenario that writes must verify the result');
    }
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

/// Settings for one app from `~/.maxprobe/config.yaml`; variables win.
class LocalSettings {
  LocalSettings(this.keyFile, this.user, this.password);
  final String? keyFile;
  final String? user;
  final String? password;

  static LocalSettings forApp(String app) {
    final env = Platform.environment;
    final f = File(p.join(home, 'config.yaml'));
    var mine = <String, Object?>{};
    if (f.existsSync()) {
      final apps = readYaml(f)['apps'];
      if (apps is Map && apps[app] != null) {
        mine = _map(apps[app], '${f.path}: $app');
        if (mine.containsKey('password')) {
          throw Blocked(
            '${f.path}: remove the password; use the MAXPROBE_PASSWORD '
            'variable',
          );
        }
        _onlyKeys(mine, {'maximo_key_file', 'user'}, f.path);
      }
    }
    return LocalSettings(
      env['MAXPROBE_MAXIMO_KEY_FILE'] ?? mine['maximo_key_file'] as String?,
      env['MAXPROBE_USER'] ?? mine['user'] as String?,
      env['MAXPROBE_PASSWORD'],
    );
  }
}
