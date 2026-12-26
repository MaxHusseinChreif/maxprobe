import 'package:maxprobe/src/config.dart';
import 'package:maxprobe/src/runner.dart';
import 'package:maxprobe/src/verdict.dart';
import 'package:test/test.dart';

void main() {
  Verdict of({
    bool mustFail = false,
    int exit = 0,
    String text = '',
    String? problem,
    Set<String> known = const {},
    Map<String, bool> checks = const {},
  }) => decide(
    mustFail: mustFail,
    maestroExit: exit,
    maestroText: text,
    problem: problem,
    known: known,
    checks: checks,
  ).verdict;

  test('passes only when every part is good', () {
    expect(of(), Verdict.pass);
    expect(of(known: {'KI'}), Verdict.passWithKnownIssues);
    expect(of(checks: {'a': true, 'b': false}), Verdict.fail);
    expect(of(problem: 'crash'), Verdict.fail);
    expect(of(exit: 1, text: 'Tap... FAILED'), Verdict.fail);
  });

  test('a broken Maestro run is blocked, not a pass or an app failure', () {
    expect(of(exit: 1, text: 'java error'), Verdict.blocked);
    expect(of(exit: 1, text: 'java error', mustFail: true), Verdict.blocked);
  });

  test('a must-fail scenario passes only by failing a check', () {
    const failed = 'Assert... FAILED\nAssertion is false: "x" is visible';
    expect(of(mustFail: true, exit: 1, text: failed), Verdict.pass);
    expect(of(mustFail: true), Verdict.fail);
    expect(of(mustFail: true, exit: 1, text: 'Tap... FAILED'), Verdict.fail);
    expect(
      of(mustFail: true, exit: 1, text: failed, problem: 'crash'),
      Verdict.fail,
    );
  });

  test('exit codes are fixed', () {
    expect(Verdict.values.map((v) => v.exitCode), [0, 0, 1, 2]);
  });

  group('inspectLog', () {
    final issues = [KnownIssue('KI', RegExp('load font'))];
    test('looks past a known issue to a later unknown one', () {
      final r = inspectLog(
        '',
        'E/flutter: Unhandled Exception: load font x\n'
            'E/flutter: Unhandled Exception: Null check operator',
        'com.demo',
        issues,
      );
      expect(r.problem, contains('Null check'));
    });
    test('reports known issues, crashes and freezes', () {
      final r = inspectLog(
        '',
        'E/flutter: Unhandled Exception: load font x',
        'com.demo',
        issues,
      );
      expect(r.problem, isNull);
      expect(r.known, {'KI'});
      expect(
        inspectLog('Process: com.demo', '', 'com.demo', []).problem,
        contains('crashed'),
      );
      expect(
        inspectLog('', 'ANR in com.demo', 'com.demo', []).problem,
        contains('responding'),
      );
    });
  });

  test('flow values become Maestro variables', () {
    expect(
      useVariables(r'${PASSWORD} ${other}', ['PASSWORD']),
      r'${MAESTRO_PASSWORD} ${other}',
    );
  });
}
