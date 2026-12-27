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

## Set up an app

From the app's folder:

```
maxprobe init --name my-app --package com.example.app
```

This creates `.maxprobe/` with a first scenario and an `.env` file. Fill in the `.env`:

```
SERVER_URL=https://maximo.example.com/maximo
USERNAME=...
PASSWORD=...
```

Any server works. If your Maximo version needs an API key, add `API_KEY=...` too.

Commit `.maxprobe/` to the app's repository. Git ignores the `.env`, so everyone has their own. If the app already has `.maxprobe/`, run `maxprobe init` on its own to get your `.env`. To add tests, see [Writing scenarios](docs/scenarios.md).

**The app connects to the server built into its APK, not to `SERVER_URL`.** The `.env` gives the login that is typed into the app and the server where results are checked, so use the same server as the APK.

## Test an app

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

## Two projects at once

Each project has its own `.env` and its own emulator, up to two at a time. `start`, `run` and `stop` only touch the emulator of the app you are in. Each emulator uses about 4 GB of memory, so on a PC with 16 GB close what you don't need. Starting two together takes about five minutes.

## Limits

Camera, QR codes, GPS, push notifications, fingerprint login and iPhone still need a person and a real phone. Typing Arabic and offline sync have not been tried yet.

## Change maxprobe

Work on a branch and open a pull request. Read [AGENTS.md](AGENTS.md) first; it applies to people too.

Only the repository owner merges into `main`. The GitHub rules for that are kept in [.github/rulesets](.github/rulesets).
