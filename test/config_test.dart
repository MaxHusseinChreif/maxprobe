import 'package:maxprobe/src/config.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  group('app.yaml', () {
    test('accepts offline and test-server apps', () {
      expect(makeApp(offlineApp).online, isFalse);
      expect(makeApp(onlineApp).maximoBase!.host, 'dev.maximo.example.com');
    });

    String online(String host, {String? base}) =>
        'name: d\npackage: c\nnetwork: allowlist\nallowed_hosts: ["$host"]\n'
        'maximo: {base: "${base ?? 'https://$host/maximo/api'}"}\n';

    test('refuses production-looking servers', () {
      for (final h in ['maxprod.example.com', 'dev.masprd.example.com']) {
        expect(() => makeApp(online(h)), blocked('looks like production'));
      }
    });

    test('refuses servers without a test label', () {
      expect(
        () => makeApp(online('maximo.example.com')),
        blocked('not treated as a test server'),
      );
      // "dev" inside another word is not a label.
      expect(
        () => makeApp(online('devices.example.com')),
        blocked('not treated as a test server'),
      );
    });

    test('refuses IP addresses, http and unlisted Maximo servers', () {
      expect(() => makeApp(online('10.0.0.5')), blocked('server name'));
      expect(
        () => makeApp(online('dev.a.com', base: 'http://dev.a.com/maximo/api')),
        blocked('https'),
      );
      expect(
        () =>
            makeApp(online('dev.a.com', base: 'https://dev.b.com/maximo/api')),
        blocked('not in allowed_hosts'),
      );
    });

    test('refuses missing network and unknown settings', () {
      expect(() => makeApp('name: d\npackage: c\n'), blocked('network'));
      expect(() => makeApp('${offlineApp}netwrok: x\n'), blocked('netwrok'));
      expect(
        () => makeApp('${offlineApp}allowed_hosts: [dev.a.com]\n'),
        blocked('offline app cannot list servers'),
      );
    });
  });

  group('scenario', () {
    const verify =
        'verify:\n  - object: mxapisr\n    order_by: -ticketid\n'
        '    match: {description: "\${MARKER}"}\n';
    AppConfig app(String yaml, String flow, {String config = onlineApp}) =>
        makeApp(config, {'a.yaml': yaml, 'a.flow.yaml': flow});

    test('a writing scenario needs a marker and a check', () {
      expect(
        () => Scenario.load(
          app('description: d\nwrites_data: true\n$verify', 'x'),
          'a',
        ),
        blocked('MARKER'),
      );
      expect(
        () => Scenario.load(
          app('description: d\nwrites_data: true\n', r'${MARKER}'),
          'a',
        ),
        blocked('must verify'),
      );
      final ok = Scenario.load(
        app('description: d\nwrites_data: true\n$verify', r'${MARKER}'),
        'a',
      );
      expect(ok.writesData, isTrue);
      expect(ok.verify.single.count, 1);
    });

    test('an offline app cannot log in or write', () {
      expect(
        () => Scenario.load(
          app('description: d\nlogin: true\n', 'x', config: offlineApp),
          'a',
        ),
        blocked('offline app'),
      );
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
