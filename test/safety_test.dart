import 'dart:io';
import 'dart:typed_data';

import 'package:maxprobe/src/cli.dart';
import 'package:maxprobe/src/config.dart';
import 'package:maxprobe/src/device.dart';
import 'package:maxprobe/src/dns_filter.dart';
import 'package:maxprobe/src/maximo.dart';
import 'package:maxprobe/src/redact.dart';
import 'package:maxprobe/src/templates.dart';
import 'package:maxprobe/src/verdict.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'helpers.dart';

class FakeDevice extends Device {
  FakeDevice({this.network = false, this.names = const {}});
  final bool network;
  final Set<String> names;
  bool airplaneOn = false;
  @override
  Future<bool> airplane([bool? on]) async => airplaneOn = on ?? airplaneOn;
  @override
  Future<bool> pings(String address) async => network;
  @override
  Future<bool> resolves(String name) async => names.contains(name);
}

/// Reports each amount of free memory in turn, then keeps the last one.
class MemoryDevice extends Device {
  MemoryDevice(this.freeMb);
  final List<int> freeMb;
  int reads = 0;
  @override
  Future<String> sh(String cmd, {bool check = true}) async {
    final mb = freeMb[reads < freeMb.length ? reads : freeMb.length - 1];
    reads++;
    return 'MemTotal: 4008384 kB\nMemFree:   ${mb * 1024} kB\n';
  }
}

Uint8List question(String name, {int type = 1}) => Uint8List.fromList([
  ...[7, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0],
  for (final l in name.split('.')) ...[l.length, ...l.codeUnits],
  ...[0, 0, type, 0, 1],
]);

void main() {
  group('network guard', () {
    const host = 'dev.maximo.example.com';
    test('offline app: refuses a device that has a network', () async {
      final app = makeApp(offlineApp);
      await expectLater(
        checkNetwork(FakeDevice(network: true), app),
        blocked('offline only'),
      );
      final d = FakeDevice();
      await checkNetwork(d, app);
      expect(d.airplaneOn, isTrue);
    });

    test('offline app: a run that ends with a network is refused', () async {
      final d = FakeDevice();
      await expectLater(
        checkStillOffline(d, makeApp(offlineApp)),
        blocked('turned on during'),
      );
      expect(d.airplaneOn, isTrue);
      await checkStillOffline(d, makeApp(offlineApp));
      await checkStillOffline(FakeDevice(), makeApp(onlineApp));
    });

    test('online app: refuses when other servers can be found', () async {
      final d = FakeDevice(names: {host, 'example.com'});
      await expectLater(
        checkNetwork(d, makeApp(onlineApp)),
        blocked('filter is not working'),
      );
      expect(d.airplaneOn, isTrue);
      await checkNetwork(FakeDevice(names: {host}), makeApp(onlineApp));
    });

    test('online app: refuses when Maximo cannot be found', () async {
      await expectLater(
        checkNetwork(FakeDevice(), makeApp(onlineApp), pause: Duration.zero),
        blocked('cannot be found'),
      );
    });
  });

  test('start waits until free memory stays high', () async {
    Future<int> reads(List<int> freeMb) async {
      final d = MemoryDevice(freeMb);
      await waitUntilSettled(d, pause: Duration.zero, tries: 8);
      return d.reads;
    }

    expect(await reads([900]), 3);
    expect(await reads([80, 900, 80, 900]), 6);
    expect(await reads([80]), 8);
  });

  group('DNS filter', () {
    test('reads the name and refuses malformed packets', () {
      expect(readQuestion(question('Dev.A.com'))!.name, 'dev.a.com');
      expect(readQuestion(Uint8List.fromList([1, 2, 3])), isNull);
      expect(readQuestion(question('a.com').sublist(0, 15)), isNull);
    });
    test('says a blocked name does not exist', () {
      final q = question('evil.com');
      final r = buildReply(q, readQuestion(q)!.end, false, []);
      expect(r[3] & 0x0f, 3);
      expect(r[7], 0);
    });
    test('answers an allowed name with its address', () {
      final q = question('dev.a.com');
      final r = buildReply(q, readQuestion(q)!.end, true, [
        InternetAddress('10.1.2.3'),
      ]);
      expect(r[3] & 0x0f, 0);
      expect(r.sublist(r.length - 4), [10, 1, 2, 3]);
    });
  });

  group('Maximo', () {
    late HttpServer server;
    late List<HttpRequest> seen;
    late void Function(HttpRequest) answer;
    late Maximo maximo;
    setUp(() async {
      seen = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) {
        seen.add(r);
        answer(r);
        r.response.close();
      });
      maximo = Maximo(
        Uri.parse('http://127.0.0.1:${server.port}/maximo/api'),
        'KEY123',
      );
    });
    tearDown(() async {
      maximo.close();
      await server.close(force: true);
    });

    const rule =
        'description: d\nwrites_data: true\nverify:\n  - object: mxapisr\n'
        '    order_by: -ticketid\n    match: {text: "\${MARKER}"}\n'
        '    expect: {phone: "05"}\n    during_run: [made]\n';
    Verify verify() => Scenario.load(
      makeApp(onlineApp, {'a.yaml': rule, 'a.flow.yaml': r'${MARKER}'}),
      'a',
    ).verify.single;

    test('only sends GET and hides the key in answers', () async {
      answer = (r) => r.response.write('{"echo": "KEY123"}');
      final (status, body) = await maximo.get('os/mxapisr', {'lean': '1'});
      expect((status, body['echo']), (200, '<redacted>'));
      expect(seen.single.method, 'GET');
      expect(seen.single.uri.path, '/maximo/api/os/mxapisr');
    });

    test('does not follow a redirect with the key', () async {
      answer = (r) => r.response
        ..statusCode = 302
        ..headers.set('Location', '/elsewhere');
      final (status, _) = await maximo.get('whoami');
      expect(status, 302);
      expect(seen, hasLength(1));
    });

    test('refuses full addresses and parent paths', () async {
      for (final bad in ['https://evil.com', '../x', '/x', 'a?b']) {
        await expectLater(maximo.get(bad), blocked('relative'));
      }
      expect(seen, isEmpty);
    });

    test('finds by marker and checks every value', () async {
      answer = (r) => r.response.write(
        '{"member": [{"text": "QA-1 hi", "phone": "05", '
        '"made": "2026-01-01T13:00:00+03:00"}, {"text": "other"}]}',
      );
      const values = {'MARKER': 'QA-1'};
      final at = DateTime.utc(2026, 1, 1, 10);
      final v = verify();
      final rows = await maximo.find(v, values);
      expect(rows, hasLength(1));
      expect(judge(v, rows, values, at, at).values, everyElement(isTrue));
      // One hour out, a missing value, and a missing record must each fail.
      final late = at.add(const Duration(hours: 1));
      expect(judge(v, rows, values, late, late).values, contains(false));
      final noPhone = [
        {...rows.first}..remove('phone'),
      ];
      expect(judge(v, noPhone, values, at, at).values, contains(false));
      expect(judge(v, [], values, at, at).values, everyElement(isFalse));
    });

    test('an error answer is blocked, not an empty result', () async {
      answer = (r) => r.response
        ..statusCode = 400
        ..write('{"Error": {}}');
      await expectLater(
        maximo.find(verify(), const {'MARKER': 'x'}),
        blocked('400'),
      );
    });
  });

  group('secrets', () {
    test('labelled and exact values are removed', () {
      expect(
        redact('apikey: abc {"password": "x y"} plain s3cret', ['s3cret']),
        isNot(anyOf(contains('abc'), contains('s3cret'))),
      );
    });
    test('files are scrubbed, including non-English passwords', () {
      final d = Directory.systemTemp.createTempSync('mxp_scrub');
      addTearDown(() => d.deleteSync(recursive: true));
      final f = File(p.join(d.path, 'commands.json'))
        ..writeAsStringSync('typed كلمة1 here');
      scrubDirectory(d, ['كلمة1']);
      expect(f.readAsStringSync(), 'typed <redacted> here');
    });
  });

  group('screen matching', () {
    String node(String text, int x) =>
        '<node text="$text" class="a.Button" clickable="true" '
        'bounds="[$x,0][${x + 10},10]"/>';
    List<Node> screen(String nodes) => parseScreen('<h>$nodes</h>');
    test('exact beats partial, and two matches are an error', () {
      final n = screen(node('TT', 0) + node('TT2', 50));
      expect(matchNode(n, 'TT')!.x, 5);
      expect(matchNode(n, 'zz'), isNull);
      expect(
        () => matchNode(screen(node('OK', 0) + node('OK', 50)), 'OK'),
        throwsA(isA<Failed>()),
      );
    });
  });

  group('commands', () {
    test('a query value may contain = and quotes', () {
      expect(parseQuery(['oslc.where=status="NEW"', 'a=1']), {
        'oslc.where': 'status="NEW"',
        'a': '1',
      });
      expect(() => parseQuery(['nope']), throwsFormatException);
    });

    test('init makes an app that is valid and offline', () async {
      final d = Directory.systemTemp.createTempSync('mxp_init');
      addTearDown(() => d.deleteSync(recursive: true));
      final args = ['--app', d.path];
      final code = await runCli([
        ...['init', '--name', 'demo', '--package', 'com.demo'],
        ...args,
      ]);
      expect(code, 0);
      expect(AppConfig.find(d.path).online, isFalse);
      expect(await runCli(['list', ...args]), 0);
      // A second init must not overwrite anything.
      expect(
        await runCli([
          ...['init', '--name', 'x', '--package', 'y'],
          ...args,
        ]),
        2,
      );
    });

    test('a writing scenario is refused without --allow-writes', () async {
      final app = makeApp(onlineApp, {
        'a.yaml':
            'description: d\nwrites_data: true\nverify:\n  - object: o\n'
            '    order_by: -id\n    match: {t: "\${MARKER}"}\n',
        'a.flow.yaml': r'${MARKER}',
      });
      final code = await runCli([
        ...['run', 'a', '--apk', 'none.apk', '--app', app.dir.parent.path],
      ]);
      expect(code, 2);
    });
  });

  test('the shipped skill is the same as skills/maxprobe/SKILL.md', () {
    final f = File('skills/maxprobe/SKILL.md').readAsStringSync();
    expect(skill, f.replaceAll('\r\n', '\n'));
  });
}
