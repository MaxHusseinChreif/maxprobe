import 'dart:io';

import 'package:maxprobe/src/config.dart';
import 'package:maxprobe/src/verdict.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const offlineApp = 'name: demo\npackage: com.demo\nnetwork: offline\n';
const onlineApp = '''
name: demo
package: com.demo
network: allowlist
allowed_hosts: [dev.maximo.example.com]
maximo: {base: "https://dev.maximo.example.com/maximo/api"}
known_issues:
  - {id: KI-FONT, pattern: Failed to load font}
''';

/// Writes a throwaway app folder. Keys of [files] are scenario file names.
AppConfig makeApp(String yaml, [Map<String, String> files = const {}]) {
  final dir = Directory.systemTemp.createTempSync('mxp_test');
  addTearDown(() => dir.deleteSync(recursive: true));
  final root = Directory(p.join(dir.path, '.maxprobe'))..createSync();
  File(p.join(root.path, 'app.yaml')).writeAsStringSync(yaml);
  for (final f in files.entries) {
    File(p.join(root.path, 'scenarios', f.key))
      ..createSync(recursive: true)
      ..writeAsStringSync(f.value);
  }
  return AppConfig.load(root);
}

Matcher blocked(String part) =>
    throwsA(isA<Blocked>().having((e) => e.message, 'message', contains(part)));
