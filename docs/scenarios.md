# Writing scenarios

A scenario is two files in the app's `.maxprobe/scenarios/`.

## The screen steps: `create-sr.flow.yaml`

These use [Maestro's format](https://docs.maestro.dev). maxprobe installs a clean copy of the app and opens it first.

```yaml
appId: com.example.app
---
- runFlow: login.flow.yaml
- tapOn: "New request.*"
- tapOn: "Details.*"
- inputText: ${MARKER} automated test
- hideKeyboard
- tapOn: "Submit"
- extendedWaitUntil:
    visible: "Created successfully.*"
    timeout: 45000
```

- Labels are patterns that must match the whole text, so end with `.*` when a label has more after it.
- Close the keyboard before pressing something it may cover.
- To lose the network during a test, use `setAirplaneMode: enabled`, and `disabled` to get it back. To have none from the start, put `offline: true` in the other file.
- To replace existing text, tap the right end of the field first (`point: "95%,50%"`), then use `eraseText`.

## What must be true: `create-sr.yaml`

```yaml
description: A request made in the app is saved once with the right values.
login: true          # provides ${USER} and ${PASSWORD} from .env
writes_data: true    # shown in the list, so people know

inputs:
  PHONE: "0500000000"

verify:
  - object: mxapisr
    order_by: -ticketid
    match:
      description_longdescription: ${MARKER}
    count: 1
    expect:
      reportedphone: ${PHONE}
    during_run: [reportdate]
```

| Setting | Meaning |
|---|---|
| `match` | Finds records whose field contains this text, among the newest 50 |
| `count` | How many must exist |
| `expect` | Exact values the record must have |
| `during_run` | Dates that must fall within the run, give or take a minute |
| `must_fail` | The scenario passes only if a check fails. Use one per app to prove failures are reported |

`${MARKER}` is new for every run, so each record can be traced to its test.

## Before you share a scenario

1. Run it and see it pass.
2. Change one expected value, see it fail, and put it back.
3. Check that it uses dummy phone numbers and email addresses.
