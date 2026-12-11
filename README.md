# Pixel Perch

Pixel Perch is a local-first Mac companion for AI coding sessions. The first development checkpoint is a command-line discovery probe for Claude Code and Codex CLI.

## Try discovery

On macOS 14 or later with Swift 6, start Claude Code or Codex normally in a terminal tab. In another tab, run these commands from the Pixel Perch checkout:

```sh
swift test
swift run perch-discover
```

The probe prints JSON with an agent name, PID, process start time and controlling terminal for each matching process owned by your user. Start another session in the same directory to see a separate process. Run the probe again after one exits to check that it disappears.

Discovery matches known local executable paths and a controlling terminal. The results are candidates. Hooks will confirm session identity and supply activity in a later checkpoint. Terminal focus will use its own destination check.
