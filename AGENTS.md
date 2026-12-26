# Working on maxprobe

This is the shared tool. Scenarios for a client app belong in that app's own repository, under `.maxprobe/`, never here.

- Run `dart format .`, `dart analyze` and `dart test` before handing work back. The tests need no device.
- Exit codes are a contract: 0 passed, 1 the app failed, 2 could not run. Never turn 1 or 2 into 0.
- The safety rules live in `guard` and `checkNetwork` (`device.dart`), `AppConfig.load` (`config.dart`) and `Maximo` (`maximo.dart`). Don't weaken them or add a way to skip them. A change there needs a test that fails without it.
- `Maximo` only reads. Don't add POST, PATCH or DELETE.
- Never put passwords on a command line or in a file.
- `skills/maxprobe/SKILL.md` and `lib/src/templates.dart` hold the same text; change both.
- No client names, server addresses or credentials in this repository, including in tests.
- Call Java programs through `java`, not their `.bat` files. Windows splits arguments at `;` and `&`.
