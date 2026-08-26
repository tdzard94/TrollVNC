# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

TrollVNC is a VNC server for iOS (jailbroken, rootless/roothide, and TrollStore/bootstrap) that streams the device screen over RFB and injects synthetic touch/keyboard input. It is built with the **Theos** tweak/tool framework (not Xcode directly, except the standalone app subproject), targets **arm64 iOS 14.0+**, compiles as **Objective-C++ with `-std=c++20` and ARC**, and links prebuilt static libraries (LibVNCServer, libjpeg-turbo, OpenSSL, etc.). Licensed GPLv2.

## Build & Run

The build is driven by **`gmake`** (GNU make) plus Theos installed at `~/theos` or `~/theos-roothide`. Configuration is selected by **sourcing an env script from `devkit/`** before running make — each sets `THEOS`, `THEOS_PACKAGE_SCHEME`, `THEOS_DEVICE_SIMULATOR`, and `THEBOOTSTRAP`:

| Scheme | Env script | Output / target |
|---|---|---|
| `default` (legacy rootful) | `devkit/default.sh` | `.deb`, installs to `/` |
| `rootless` | `devkit/rootless.sh` | `.deb`, installs to `/var/jb` |
| `roothide` | `devkit/roothide.sh` | `.deb`, uses `~/theos-roothide` |
| `bootstrap` (TrollStore) | `devkit/bootstrap.sh` | also builds `trollvncmanager` + the `.app` + `.tipa` |
| simulator | `devkit/simulator.sh` | dev/debug on a booted iOS Simulator |

```sh
# Build one scheme (FINALPACKAGE=1 strips debug, mirrors CI):
source devkit/rootless.sh && FINALPACKAGE=1 gmake clean package

# Build all device schemes in sequence:
devkit/build-all.sh

# Simulator dev loop: build, then run the daemon against a booted simulator.
source devkit/simulator.sh && gmake
devkit/sim-root.sh      # one-time: symlink the sim sandbox so /var/mobile resolves
devkit/sim-spawn.sh     # spawns trollvncserver -daemon, tees logs to terminal + sandbox tmp
```

Artifacts land in `packages/`. `PACKAGE_VERSION` is set at the top of the root `Makefile`. CI (`.github/workflows/build.yml`) builds all four schemes on `macos-14`; pushing to the `release` branch publishes a GitHub Release.

**There is no automated test suite** — this is a system daemon. Verify changes by running on the simulator (`devkit/sim-spawn.sh`) or a device and connecting a VNC viewer.

## Architecture

Four build products, all from one repo:

1. **`trollvncserver`** (`src/trollvncserver.mm`, ~5k lines) — the core daemon and the bulk of the logic. Runs as user `mobile` under launchd (`com.82flex.trollvnc`, see `layout/Library/LaunchDaemons/`). Launched two ways: `trollvncserver <CLI flags>` for interactive use, or **`trollvncserver -daemon`** which ignores most flags and reads configuration from preferences (see below). The file is organized by `#pragma mark` sections; the key one is **Frame Handlers → `handleFramebuffer()`**, the capture→scale→rotate→dirty-detect→push pipeline that feeds LibVNCServer.

2. **`trollvncmanager`** (`src/trollvncmanager.mm`) — built **only in `bootstrap` mode** (`THEBOOTSTRAP=1`). TrollStore apps cannot install LaunchDaemons, so the manager uses `TRWatchDog` to supervise `trollvncserver -daemon` itself (process spawn, throttle, restart, vnode-delete self-monitoring). In dpkg/jailbreak schemes this role is filled by launchd instead.

3. **`TrollVNCPrefs.bundle`** (`prefs/TrollVNCPrefs/`) — the Settings → TrollVNC pane (Preferences.framework / `PSListController`). Also hosts the live client-list UI (`TVNCClientListController`) which talks to the daemon over the control socket.

4. **`CCTrollVNC.bundle`** (`prefs/CCTrollVNC/`) — a Control Center toggle module (`ControlCenterUIKit`).

The standalone **`app/TrollVNC/`** is a real Xcode project (`xcodeproj.mk`) used for the bootstrap/TrollStore `.tipa`. It bundles the server, manager, prefs bundle, and noVNC web client into one `.app`. **`Control.h`, `TaskProcess+ObjC.swift` in `src/` are symlinks into `app/TrollVNC/TrollVNC/`** — edit the canonical copy under `app/`.

### Supporting modules in `src/`

- `ScreenCapturer.mm` — IOSurface + CoreAnimation render-server capture driven by `CADisplayLink`, zero-copy wrapped as `CMSampleBuffer` (ARGB). Main-thread only.
- `STHIDEventGenerator.mm` (~65 KB) — synthetic HID injection via IOKit: touch/drag, keyboard usages, Home/Power buttons, media/consumer keys, rotation-aware coordinate mapping.
- `ClipboardManager.mm` — UTF-8 `UIPasteboard` sync via Darwin notifications, with echo-suppression for remote-originated sets.
- `BulletinManager.mm` — connect/disconnect banners via UserNotifications.
- `TRWatchDog.mm` — a launchd-style process supervisor (states, throttle, keep-alive) used by the manager.
- `OhMyJetsam.mm` — a `__attribute__((constructor(101)))` that calls `memorystatus_control` to exempt the process from jetsam/memory limits. Linked into **both** server and manager. No-op on simulator.
- `Logging.h` — `TVLog` / `TVLogVerbose` macros gated on `tvncLoggingEnabled` / `tvncVerboseLoggingEnabled` globals.

### Configuration flow (`-daemon` mode)

`parseDaemonOptions()` resolves config in priority order: bundled **`Managed.plist`** (in `TrollVNCPrefs.bundle`, for locked-down fleet deployment) → `NSUserDefaults` persistent domain **`com.82flex.trollvnc`** → (simulator only) plist at `$TROLLVNC_SANDBOX_PATH/Library/Preferences/com.82flex.trollvnc.plist`. Each key is range-validated/clamped with a `TVLog` on adjustment. The prefs pane and Managed.plist keys are documented in `README.md`; mirror that doc and the CLI flag semantics when adding an option (CLI flag → `parseCLI`, pref key → `parseDaemonOptions`, plist gen → `devkit/gen-managed-plist.sh`).

### Control socket

A localhost-only TCP protocol (default port from `Control.h` `kTvDefaultCtlPort = 46752`; enabled via `-c`) lets the prefs/app UI manage live clients. Line-based text commands: `count`, `list`, `subscribe on|off`, `disconnect <id>`, `kick <id>`, `block <id>`; replies are `OK\n` / `ERR <reason>\n`. Client IDs are stable 8-char hashes per fd.

## Conventions

- **Formatting**: `.clang-format` (LLVM base, 4-space indent, **120-column limit**). Run clang-format on changed C/ObjC/C++.
- **Localization**: managed by **BartyCrouch** (`.bartycrouch.toml`); source locale is **`zh-Hans`**, localizations are `en` + `zh-Hans`, custom function `LocalizedStringResource`. Don't hand-edit generated `.strings` ordering — let BartyCrouch normalize.
- **Reverse connections** (viewer / UltraVNC repeater) disable the local listen port, HTTP/WebSockets, and Bonjour — preserve that invariant when touching networking setup.
- Prebuilt dependency static libs live in `lib/` with headers in `include/` (SPI headers in `include-spi/`, simulator variants in `*-simulator/`); they are built separately via <https://github.com/Lessica/BuildVNCServer>.
