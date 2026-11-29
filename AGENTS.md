# AGENTS.md

This file provides guidance when working with code in this repository.

Eclipse WebStation is a practice FTC Driver Station: one Zig binary (`eclipse-web-station`) that speaks Robocol (UDP) to a Robot Controller / Control Hub and serves a local web UI at `http://127.0.0.1:8740/`. It is not for competition use.

## Commands

Requires Zig 0.17. No external dependencies.

```bash
zig build run      # build and run (args after --: --host, --port, --no-browser)
zig build test     # all unit tests
zig fmt .          # format all .zig and .zon files
```

`WEBSTATION_DEBUG=1` enables a JSONL session log (path printed at startup; see `src/log.zig`).

## Code style

Keep comments, commit messages, and notes brief. Explain _why_ the code is needed, not _what_ it does. Use clear, simple, and natural English that is easy for non-native speakers to understand.

## Architecture

```
src/
  main.zig        CLI, starts AppState and the web server
  lib.zig         AppState, dispatch() of UI commands
  web.zig         HTTP server and routes
  views.zig       server-side HTML rendering
  robocol.zig     Robocol client (UDP)
  gamepad.zig     gamepad packets
  config.zig      robot config XML checks
  diag.zig        error messages for the user
  log.zig         debug session log
  simulator.zig   fake Robot Controller
web/
  index.html      connect page
  station.html    station page
  station.js      the only page script
  styles.css
  vendor/         htmx
```

### Server (`src/`)

- `lib.zig`: `AppState` owns one ref-counted `RobocolClient` (`currentClient()` + `release()`). Never hold `client_mutex` across slow robot calls. New UI commands go in `dispatch()`.
- `web.zig`: `POST /api/<command>` calls `AppState.dispatch`. Keep the CSRF and DNS-rebinding checks (JSON content type, matching `Origin`, loopback `Host`) on new routes.
- `views.zig`: `{{ slot }}` templates are checked at comptime. Each slot is a whole element with an id.
- `robocol.zig`: targets FTC SDK 12.0 / Robocol 124. Local port 20884 is required, so the old client must release it before reconnecting.
- `gamepad.zig`: follows SDK 12.0 Driver Station rules (v5 payload, deadzones, neutral on disconnect, zero after 500 ms of page silence). Only gamepad1 is sent.
- `diag.zig`: call `diag.fail(fmt, args)` and return `error.Failed` to show a message to the user.

Connecting: HTTP GET `/js/rcInfo.json` on port 8080 (needs a `User-Agent`), then Robocol with a 5 s timeout.

### Client (`web/`)

- The station page polls `/station` every 500 ms with htmx. Only changed sections are returned and swapped out-of-band.
- `station.js` calls `/api/<command>` and sends gamepad input (browser Gamepad API or keyboard).
- Web files are embedded. Add new ones to `web_files` in `build.zig` and `assets` in `src/web.zig`.

## Simulator

`src/simulator.zig` is an in-memory fake Robot Controller, so the app can be tried without a robot.

```bash
zig build simulator                # listen on 127.0.0.1:20885
zig build simulator -- ADDRESS     # listen on another address
```

Run it in one terminal and `zig build run` in another. The startup auto-connect tries `192.168.43.1` (Control Hub), `192.168.49.1` (phone RC), then the simulator.

It listens on 20885 because the app owns 20884, and it also answers the `/js/rcInfo.json` HTTP probe. Integration tests connect a real `RobocolClient` to it. Its `Crash Test` OpMode sends a stack trace, like a crashing user OpMode.

## CI

`.github/workflows/tests.yml` runs on pull requests and pushes to `main`:

```bash
zig fmt --check build.zig build.zig.zon src
zig build test
```

`release.yml` cross-builds all 8 platforms on Ubuntu and tests the Linux targets under qemu, e.g.:

```bash
zig build test -Dtarget=aarch64-linux-musl -fqemu
```

## Release

Zig cross-compiles every platform from any host, so all prebuilt binaries are built on the Ubuntu CI runner, not on native Windows or macOS runners. `scripts/build-release.sh` writes archives (`.tar.gz`, or `.zip` for Windows) and `SHA256SUMS` into `dist/`.

```bash
scripts/build-release.sh                  # all 8 platforms
scripts/build-release.sh linux-arm64      # only the named platforms
VERSION=1.2.3 scripts/build-release.sh    # set the version the binary reports
```

Platforms: `linux-{x86_64,arm64,armv7,riscv64}` (static musl), `windows-{x86_64,arm64}`, `macos-{arm64,x86_64}`.

To publish, push a `v*` tag (e.g. `v1.2.3`). `release.yml` builds with that version and creates the GitHub release with all archives and checksums.
