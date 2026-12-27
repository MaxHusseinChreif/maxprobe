import 'dart:io';

import 'package:maxprobe/src/cli.dart';
import 'package:maxprobe/src/config.dart';
import 'package:maxprobe/src/device.dart';
import 'package:maxprobe/src/dns.dart';
import 'package:maxprobe/src/maximo.dart';
import 'package:maxprobe/src/redact.dart';
import 'package:maxprobe/src/templates.dart';
import 'package:maxprobe/src/verdict.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'helpers.dart';

class FakeDevice extends Device {
  FakeDevice({this.names = const {}, this.stuck = false}) : super(slots.first);
  final Set<String> names;
  final bool stuck;
  bool airplaneOn = false;
  @override
  Future<bool> airplane([bool? on]) async =>
      airplaneOn = stuck ? airplaneOn : on ?? airplaneOn;
  @override
  Future<bool> resolves(String name) async => names.contains(name);
}

/// Reports each amount of free memory in turn, then keeps the last one.
class MemoryDevice extends Device {
  MemoryDevice(this.freeMb) : super(slots.first);
  final List<int> freeMb;
  int reads = 0;
  @override
  Future<String> sh(String cmd, {bool check = true}) async {
    final mb = freeMb[reads < freeMb.length ? reads : freeMb.length - 1];
    reads++;
    return 'MemTotal: 4008384 kB\nMemFree:   ${mb * 1024} kB\n';
  }
}

void main() {
  group('network', () {
    const host = 'maximo.example.com';
    Future<void> set(FakeDevice d, {bool on = true, String? host}) =>
        setNetwork(d, on: on, host: host, pause: Duration.zero);

    test('is off for an offline scenario, and back on for the next', () async {
      final d = FakeDevice(names: {host});
      await set(d, on: false, host: host);
      expect(d.airplaneOn, isTrue);
      await set(d, host: host);
      expect(d.airplaneOn, isFalse);
      await expectLater(
        set(FakeDevice(stuck: true), on: false),
        blocked('airplane mode'),
      );
    });

    test('says so when the server cannot be found', () async {
      await expectLater(set(FakeDevice(), host: host), blocked('SERVER_URL'));
      // Without a server there is nothing to wait for.
      await set(FakeDevice());
    });
  });

  test('the emulator gets a DNS server that answers', () async {
    // Knows one name only, and says that any other does not exist.
    final dns = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(dns.close);
    dns.listen((_) {
      final d = dns.receive();
      if (d == null) return;
      final ok = String.fromCharCodes(d.data).contains('internal');
      final reply = [...d.data]
        ..[3] = ok ? 0x80 : 0x83
        ..[7] = ok ? 1 : 0;
      dns.send(reply, d.address, d.port);
    });
    Future<String?> find(String host) =>
        workingDns(host, servers: ['127.0.0.9', '127.0.0.1'], port: dns.port);
    expect(await find('internal.example.com'), '127.0.0.1');
    expect(await find('unknown.example.com'), isNull);
  });

  test('only a command that adb never sent is repeated', () {
    expect(adbWasBusy('* daemon still not running'), isTrue);
    expect(adbWasBusy('adb.exe: device offline'), isFalse);
    expect(adbWasBusy('Failure [INSTALL_FAILED]'), isFalse);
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
      makeApp(files: {'a.yaml': rule, 'a.flow.yaml': r'${MARKER}'}),
      'a',
    ).verify.single;

    test('only sends GET and hides the key in answers', () async {
      answer = (r) => r.response.write('{"echo": "KEY123"}');
      final (status, body) = await maximo.get('os/mxapisr', {'lean': '1'});
      expect((status, body['echo']), (200, '<redacted>'));
      expect(seen.single.method, 'GET');
      expect(seen.single.uri.path, '/maximo/api/os/mxapisr');
    });

    test('uses API_KEY when filled in, otherwise the login', () async {
      answer = (r) => r.response.write('{}');
      final env =
          'SERVER_URL=http://127.0.0.1:${server.port}/maximo\n'
          'USERNAME=u\nPASSWORD=p\n';
      for (final text in [env, '${env}API_KEY=k\n']) {
        final m = Maximo.forApp(makeApp(env: text));
        addTearDown(m.close);
        await m.get('whoami');
      }
      expect(seen[0].uri.path, '/maximo/api/whoami');
      expect(seen[0].headers.value('maxauth'), 'dTpw');
      expect(seen[0].headers.value('apikey'), isNull);
      expect(seen[1].headers.value('apikey'), 'k');
      expect(seen[1].headers.value('maxauth'), isNull);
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

    test('a refused sign-in says what to check in .env', () async {
      answer = (r) => r.response.statusCode = 401;
      const values = {'MARKER': 'x'};
      await expectLater(
        maximo.find(verify(), values),
        blocked('check API_KEY in .env'),
      );
      final m = Maximo(maximo.base, 'dTpw', header: 'maxauth');
      addTearDown(m.close);
      await expectLater(
        m.find(verify(), values),
        blocked('check USERNAME and PASSWORD in .env'),
      );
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

  group('two emulators', () {
    late List<Slot> pair;
    late Directory folder;
    setUp(() {
      folder = Directory.systemTemp.createTempSync('mxp_slots');
      pair = [Slot(1, folder.path), Slot(2, folder.path)];
    });
    tearDown(() => folder.deleteSync(recursive: true));
    AppConfig named(String n) => makeApp(yaml: demoApp.replaceFirst('demo', n));

    test('share no device, address, port or file', () {
      for (final part in <Object Function(Slot)>[
        (s) => s.serial,
        (s) => s.maestroPort,
        (s) => s.stateFile.path,
        (s) => s.lock.path,
      ]) {
        expect(part(pair[0]), isNot(part(pair[1])));
      }
    });

    test('two apps get one each, and a third is told what to stop', () {
      expect(claim(named('a'), {}, from: pair), pair[0]);
      expect(claim(named('b'), {}, from: pair), pair[1]);
      expect(
        () => claim(named('c'), {}, from: pair),
        throwsA(
          isA<Blocked>().having(
            (e) => 'maxprobe stop --app'.allMatches(e.message).length,
            'stop commands',
            2,
          ),
        ),
      );
      expect(pair[0].state!['app'], 'a');
    });

    test('an old record is reused, but never a running emulator', () {
      claim(named('a'), {}, from: pair);
      pair[0].stateFile.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final running = {pair[0].serial};
      expect(claim(named('b'), running, from: pair), pair[1]);
      expect(claim(named('c'), {}, from: pair), pair[0]);
    });

    test('an app cannot use an emulator started for another', () async {
      expect(() => deviceFor(named('nobody')), blocked('no emulator'));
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

    test('init makes a valid app with an .env that Git ignores', () async {
      final d = Directory.systemTemp.createTempSync('mxp_init');
      addTearDown(() => d.deleteSync(recursive: true));
      final args = ['--app', d.path];
      final create = [
        ...['init', '--name', 'demo', '--package', 'com.demo'],
        ...args,
      ];
      File file(String n) => File(p.join(d.path, '.maxprobe', n));
      expect(await runCli(['init', ...args]), 2);
      expect(await runCli(create), 0);
      expect(await runCli(['list', ...args]), 0);
      final env = file('.env').readAsStringSync();
      for (final n in ['SERVER_URL=', 'USERNAME=', 'PASSWORD=']) {
        expect(env.split('\n'), contains(n));
      }
      expect(file('.gitignore').readAsLinesSync(), contains('.env'));

      // Running it again must not overwrite anything.
      file('.env').writeAsStringSync('mine');
      expect(await runCli(create), 2);
      expect(file('.env').readAsStringSync(), 'mine');

      // A teammate who cloned the app gets only the missing .env.
      file('.env').deleteSync();
      file('.gitignore').writeAsStringSync('runs/');
      file('app.yaml').writeAsStringSync('name: kept\npackage: c\n');
      expect(await runCli(['init', ...args]), 0);
      expect(file('.env').readAsStringSync(), env);
      expect(file('.gitignore').readAsLinesSync(), ['runs/', '.env']);
      expect(AppConfig.find(d.path).name, 'kept');
    });
  });

  test('the shipped skill is the same as skills/maxprobe/SKILL.md', () {
    final f = File('skills/maxprobe/SKILL.md').readAsStringSync();
    expect(skill, f.replaceAll('\r\n', '\n'));
  });
}
