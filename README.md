# maxprobe

Tests our Flutter apps on an Android emulator and checks the result in IBM Maximo. People, Claude Code, Codex and scripts all use the same commands and get the same verdict.

## Install

You need Flutter with Dart 3.11 or newer, Android Studio with an x86_64 Google Play emulator image and the command-line tools, Java 17 or newer, and about 8 GB of free disk space. It has been run on Windows only.

```
dart pub global activate --source git https://github.com/MaxHusseinChreif/maxprobe.git
maxprobe setup
```

`setup` downloads Maestro (350 MB) and creates an emulator named `maxprobe`. If Windows can't find `maxprobe`, add `%LOCALAPPDATA%\Pub\Cache\bin` to your PATH.

To teach Claude Code and Codex to use it, run `maxprobe skill` once. It adds a skill to `.claude` and `.agents` in your user folder.

## Test an app

From the app's folder:

```
maxprobe list
maxprobe start
maxprobe run login --apk build/app/outputs/flutter-apk/app-release.apk
maxprobe stop
```

Or ask your agent: "Use maxprobe to test this APK."

The APK must include x86_64: `flutter build apk --release --target-platform android-arm64,android-x64`. The emulator uses 4 GB of memory, so on a PC with 16 GB don't build while it is running. `start` takes about three minutes, because it waits until Android has settled.

| Result | Exit code | Meaning |
|---|---|---|
| `PASS` | 0 | Every check succeeded |
| `PASS_WITH_KNOWN_ISSUES` | 0 | Only problems already listed in `app.yaml` appeared |
| `FAIL` | 1 | A check failed |
| `BLOCKED` | 2 | The test could not run, so it says nothing about the app |

Evidence is saved in `.maxprobe/runs/`, which Git ignores. Screenshots can show client data, so take care when sharing them.

## Your settings

These stay on your PC. Create `.maxprobe/config.yaml` in your user folder:

```yaml
apps:
  my-app:
    maximo_key_file: C:/path/to/key.txt   # the file holds only the key
    user: TESTUSER
```

Set the password in the terminal you test from:

```powershell
$env:MAXPROBE_PASSWORD = Read-Host "Password"
```

Start Claude Code or Codex from that same terminal so it can log in without the password being in the chat.

## Add an app

```
maxprobe init --name my-app --package com.example.app
```

This creates `.maxprobe/` in the app's folder. Commit it to the app's repository. See [Writing scenarios](docs/scenarios.md).

## Safety

- An `offline` app runs only when the emulator has no network. Scenarios that turn it on are refused, no server name can be found even if something else does, and the network is checked again after each run.
- An `allowlist` app can look up only the servers in its `app.yaml`. Its Maximo server must have a label such as `dev`, `test` or `uat` in its name, and any name that looks like production is refused.
- No password is typed until the app has asked for the approved Maximo server.
- maxprobe itself only reads from Maximo. Scenarios that save data through the app need `--allow-writes`.

The allowlist works on server names. An app built to use a bare IP address would get past it, so check for that before adding an app.

## Limits

Camera, QR codes, GPS, push notifications, fingerprint login and iPhone still need a person and a real phone. Typing Arabic and offline sync have not been tried yet.

## Change maxprobe

Work on a branch and open a pull request. Read [AGENTS.md](AGENTS.md) first; it applies to people too.

Only the repository owner merges into `main`. The GitHub rules for that are kept in [.github/rulesets](.github/rulesets).
