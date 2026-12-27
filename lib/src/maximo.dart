import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'config.dart';
import 'redact.dart';
import 'verdict.dart';

/// Reads Maximo to check results. It has no method that can change data.
class Maximo {
  Maximo(this.base, this._key, {this.header = 'apikey', HttpClient? client})
    : _client = client ?? HttpClient() {
    _client.connectionTimeout = const Duration(seconds: 15);
    // Certificates are always checked and the PC's proxy is not used.
    _client.findProxy = (_) => 'DIRECT';
  }

  /// Uses API_KEY when it is filled in, otherwise the test user.
  static Maximo forApp(AppConfig app) {
    final env = app.env;
    final key = env.apiKey;
    return key != null
        ? Maximo(env.api, key)
        : Maximo(env.api, env.maxauth, header: 'maxauth');
  }

  final Uri base;
  final String _key;

  /// `apikey`, or `maxauth` for Maximo 7.
  final String header;
  final HttpClient _client;

  /// Says which sign-in was used, because the person chooses it in `.env`.
  String refused(int status) => header == 'apikey'
      ? 'Maximo refused the API key ($status); check API_KEY in .env, and that '
            'its user may read this data'
      : 'Maximo refused the login ($status); check USERNAME and PASSWORD in '
            '.env. Maximo 9 needs an API_KEY there too';

  void close() => _client.close(force: true);

  Future<(int, Map<String, Object?>)> get(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (!RegExp(r'^[A-Za-z0-9_/~-]+$').hasMatch(path) || path.startsWith('/')) {
      throw Blocked('use a relative Maximo path such as os/mxapisr');
    }
    final root = base.path.replaceAll(RegExp(r'/+$'), '');
    final uri = base.replace(
      path: '$root/$path',
      queryParameters: query.isEmpty ? null : query,
    );
    try {
      return await _send(uri).timeout(const Duration(seconds: 40));
    } on IOException catch (e) {
      throw Blocked('Maximo not reachable: ${redact('$e', [_key])}');
    } on TimeoutException {
      throw Blocked('Maximo did not answer in time');
    }
  }

  Future<(int, Map<String, Object?>)> _send(Uri uri) async {
    final req = await _client.getUrl(uri);
    req.followRedirects = false;
    req.headers
      ..set(header, _key)
      ..set('Accept', 'application/json');
    final res = await req.close();
    final text = (await res.transform(utf8.decoder).join()).replaceAll(
      _key,
      '<redacted>',
    );
    try {
      final j = jsonDecode(text);
      if (j is Map<String, Object?>) return (res.statusCode, j);
    } on FormatException {
      // Falls through to the shortened text below.
    }
    return (
      res.statusCode,
      {'text': text.length > 300 ? text.substring(0, 300) : text},
    );
  }

  /// The newest records whose fields contain the text in [Verify.match].
  Future<List<Map<String, Object?>>> find(
    Verify v,
    Map<String, String> values,
  ) async {
    final (status, body) = await get('os/${v.object}', {
      'lean': '1',
      'oslc.select': v.fields.join(','),
      'oslc.orderBy': v.orderBy,
      'oslc.pageSize': '50',
    });
    if (status == 401 || status == 403) throw Blocked(refused(status));
    final rows = body['member'];
    if (status != 200 || rows is! List) {
      throw Blocked('Maximo returned $status for ${v.object}');
    }
    final match = v.match.map((k, t) => MapEntry(k, expand(t, values)));
    return [
      for (final r in rows.whereType<Map<String, Object?>>())
        if (match.entries.every((e) => '${r[e.key] ?? ''}'.contains(e.value)))
          r,
    ];
  }
}

/// Compares records with a rule. Returns check name to passed.
Map<String, bool> judge(
  Verify v,
  List<Map<String, Object?>> rows,
  Map<String, String> values,
  DateTime start,
  DateTime end,
) {
  const slack = Duration(minutes: 1);
  final r = rows.isEmpty ? const <String, Object?>{} : rows.first;
  bool during(String f) {
    final t = DateTime.tryParse('${r[f] ?? ''}');
    return t != null &&
        t.isAfter(start.subtract(slack)) &&
        t.isBefore(end.add(slack));
  }

  return {
    '${v.object}: ${v.count} record(s)': rows.length == v.count,
    if (v.count > 0) ...{
      for (final e in v.expect.entries)
        '${v.object}: ${e.key}':
            r[e.key] != null && '${r[e.key]}' == expand(e.value, values),
      for (final f in v.duringRun)
        '${v.object}: $f is during the run': during(f),
    },
  };
}
