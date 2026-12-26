import 'dart:io';

import 'package:maxprobe/src/cli.dart';

Future<void> main(List<String> args) async => exit(await runCli(args));
