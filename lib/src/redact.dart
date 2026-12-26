import 'dart:convert';
import 'dart:io';

final _labelled = RegExp(
  r'''((?:api[_-]?key|authorization|password|maxauth|cookie|token|jsessionid)\W{1,4})([^\s,;"'}]+)''',
  caseSensitive: false,
);

/// Removes labelled secrets, and any exact [secrets], from [text].
String redact(String text, [Iterable<String> secrets = const []]) {
  var out = text;
  for (final s in secrets.where((s) => s.isNotEmpty)) {
    out = out.replaceAll(s, '<redacted>');
  }
  return out.replaceAllMapped(_labelled, (m) => '${m[1]}<redacted>');
}

/// Rewrites every text file under [dir] that contains one of [secrets].
void scrubDirectory(Directory dir, Iterable<String> secrets) {
  const text = {'.txt', '.log', '.json', '.xml', '.yaml', '.md', '.html'};
  // Latin-1 maps every byte, so files that are not valid UTF-8 survive.
  final values = [
    for (final s in secrets)
      if (s.isNotEmpty) latin1.decode(utf8.encode(s)),
  ];
  if (values.isEmpty || !dir.existsSync()) return;
  for (final f in dir.listSync(recursive: true).whereType<File>()) {
    final dot = f.path.lastIndexOf('.');
    if (dot < 0 || !text.contains(f.path.substring(dot).toLowerCase())) {
      continue;
    }
    final body = f.readAsStringSync(encoding: latin1);
    if (values.any(body.contains)) {
      f.writeAsStringSync(
        values.fold(body, (b, s) => b.replaceAll(s, '<redacted>')),
        encoding: latin1,
      );
    }
  }
}
