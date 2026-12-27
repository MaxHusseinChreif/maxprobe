import 'package:maxprobe/src/config.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  group('.env', () {
    Env env(String text) => makeApp(env: text).env;

    test('any server can be used, with or without https and /api', () {
      for (final (url, api) in [
        (
          'https://prod.example.com/maximo',
          'https://prod.example.com/maximo/api',
        ),
        ('maximo.example.com/maximo/', 'https://maximo.example.com/maximo/api'),
        ('http://10.0.0.5:9080/maximo/api', 'http://10.0.0.5:9080/maximo/api'),
        (
          'https://m.example.com/maximo/oslc',
          'https://m.example.com/maximo/oslc',
        ),
      ]) {
        expect('${env('SERVER_URL=$url').api}', api);
      }
      expect(() => env('SERVER_URL=ftp://a.com').api, blocked('web address'));
    });

    test('a password is kept exactly', () {
      for (final (line, value) in [
        ('PASSWORD=a=b#c "d', 'a=b#c "d'),
        ('PASSWORD = "with space "', 'with space '),
        ('\uFEFFPASSWORD=كلمة\r\n', 'كلمة'),
      ]) {
        expect(env(line).password, value);
      }
    });

    test('says which value is missing, or that the file is', () {
      final empty = env('# note\nSERVER_URL=\nUSERNAME=u\n');
      expect(empty.host, isNull);
      expect(() => empty.api, blocked('fill in SERVER_URL'));
      expect(() => empty.password, blocked('fill in PASSWORD'));
      final none = makeApp(env: null).env;
      expect(() => none.username, blocked('maxprobe init'));
      expect(none.secrets, isEmpty);
    });

    test('password, maxauth and API key are all hidden from evidence', () {
      final e = env('USERNAME=u\nPASSWORD=p\nAPI_KEY=k\n');
      expect(e.secrets, ['p', 'dTpw', 'k']);
    });
  });

  test('app.yaml refuses unknown settings and odd names', () {
    expect(() => makeApp(yaml: '${demoApp}nme: x\n'), blocked('nme'));
    expect(
      () => makeApp(yaml: demoApp.replaceFirst('demo', '../x')),
      blocked('lowercase letters'),
    );
  });

  group('scenario', () {
    AppConfig app(String yaml, String flow) =>
        makeApp(files: {'a.yaml': yaml, 'a.flow.yaml': flow});

    test('reads its settings', () {
      final s = Scenario.load(
        app('description: d\noffline: true\nwrites_data: true\n', 'x'),
        'a',
      );
      expect((s.offline, s.writesData, s.login), (true, true, false));
    });

    test('a password in the flow needs login: true', () {
      expect(
        () => Scenario.load(app('description: d\n', r'${PASSWORD}'), 'a'),
        blocked('login: true'),
      );
    });

    test('refuses paths as names and reserved inputs', () {
      final a = app('description: d\ninputs: {PASSWORD: x}\n', 'x');
      expect(() => Scenario.load(a, '../a'), blocked('lowercase'));
      expect(() => Scenario.load(a, 'a'), blocked('set by maxprobe'));
    });
  });

  test('expand replaces names and refuses unknown ones', () {
    expect(expand(r'a ${X} b', {'X': '1'}), 'a 1 b');
    expect(() => expand(r'${Y}', {}), blocked('Y'));
  });
}
