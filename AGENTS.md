# Working on maxprobe

This is the shared tool. Scenarios for a client app belong in that app's own repository, under `.maxprobe/`, never here.

- Run `dart format .`, `dart analyze` and `dart test` before handing work back. The tests need no device.
- Exit codes are a contract: 0 passed, 1 the app failed, 2 could not run. Never turn 1 or 2 into 0.
- Keep it simple. maxprobe doesn't decide which servers a person may use; their `.env` does.
- `Maximo` only reads. Don't add POST, PATCH or DELETE.
- Passwords and keys come only from the app's `.maxprobe/.env`. Keep them off command lines and out of saved evidence, and keep `.env` in `.gitignore`.
- Two projects can test at the same time. Anything saved or opened must belong to one app or one `Slot`.
- `skills/maxprobe/SKILL.md` and `lib/src/templates.dart` hold the same text; change both.
- No client names, server addresses or credentials in this repository, including in tests.
- Call Java programs through `java`, not their `.bat` files. Windows splits arguments at `;` and `&`.
