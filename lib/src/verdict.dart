/// The four possible results. Exit codes are a contract with CI and agents.
enum Verdict {
  pass('PASS', 0),
  passWithKnownIssues('PASS_WITH_KNOWN_ISSUES', 0),
  fail('FAIL', 1),
  blocked('BLOCKED', 2);

  const Verdict(this.label, this.exitCode);
  final String label;
  final int exitCode;
}

/// The app did something wrong.
class Failed implements Exception {
  Failed(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The test could not run properly, so it says nothing about the app.
class Blocked implements Exception {
  Blocked(this.message);
  final String message;
  @override
  String toString() => message;
}
