# Changelog

All notable changes to Tartelette are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.1.0] - 2026-12-30

Build 2.

### Upgrade and rollback

- Keep the previous app, Tart version and a backup of Tartelette's Application Support folder
  before upgrading. Existing profiles are retained.
- A single **Local socket** profile prevents v1.0.0 from reading the entire profiles file.
  Before downgrading, switch every such profile to another network mode in 1.1.0 or restore
  the previous `profiles.json` backup.
- To return to the previous app, quit the app and MCP clients, replace the app and restore its
  saved settings if needed. This does not undo VM changes or switch Tart back automatically.
  New data is not guaranteed to work in an older app; v1.0.0 has neither MCP nor managed Tart.

### Added

- **Hardware settings** support a manual unicast MAC when Tart advertises the flag, and
  editable pixel density for macOS pixel displays with Tart 2.43+. Both changes are checked
  against the saved configuration.

- **New VM templates**: the **Template** tab clones Ubuntu and sets up Docker Engine with
  Compose/Buildx or a single-node k3s cluster. The user chooses where to save a new Ed25519 key
  without a passphrase; existing key files are not replaced and only its public key enters the
  guest. The sheet shows setup phases and clone progress. Retry is restricted to that sheet's
  own clone, recipe, location and VM identity. **Stop Setup** keeps the VM and keys; a guest
  recipe may still be running. No Mac ports, services or local Docker/kubectl contexts are set
  up. The k3s kubeconfig remains in the guest and uses its own `127.0.0.1:6443`.
- **Local socket networking** lets a trusted Unix datagram peer handle Ethernet frames via
  `--net-fd` when advertised by Tart (2.41 or later). Only the peer path is saved. The app
  passes the descriptor at launch and refuses to fall back to shared networking.
- **Local vsock sockets**: **Run Options › Vsock Sockets** exposes explicitly selected guest
  vsock ports as `vsock-<port>.sock` in the VM directory with Tart 2.43 or later. Tart creates
  them with mode 0600; no Mac TCP/UDP port opens. The VM directory must be local, owned by the
  current user and not writable by group/others. Paths over 103 bytes, occupied paths (including
  residual sockets and symlinks), invalid/reserved ports and duplicates are refused. Tartelette
  does not remove occupied paths and automatic cleanup on exit or suspension is not guaranteed.

- **AI agents (MCP)**: `tartelette-mcp`, an MCP server embedded in the app, lets AI agents on the
  Mac (Claude Code, Codex, Cursor…) use the Tart VMs you share with them. Agents launch it over
  stdio, so nothing listens on a network port and it works while the app is closed. It's off by
  default: turn it on in **Settings › Agents**, then share each VM in its **Configuration** tab as
  Read, Operate or Template. Nine tools list and inspect VMs, start and stop them, clone
  disposable sandboxes from Template VMs, run commands and read or write files through the Tart
  Guest Agent. Agents can only delete VMs they created, calls have limits (timeouts, output and
  file sizes, number of agent VMs). Known tool calls are recorded in
  `~/Library/Logs/Tartelette/agents.log` when writable and shown in Settings; see the audit policy
  below for scope and exclusions.
- **Tart installed by Tartelette**: **Install Tart** on the "Tart Isn't Installed" screen
  downloads the latest official Tart release from GitHub (about 23 MB), checks its SHA-256 against
  the release's checksums file and that `tart.app` is signed by Tart's developer (Cirrus Labs,
  team `9M2P8L4D89`) and unmodified, and keeps it in `~/Library/Application Support/Tartelette/Tart`,
  with progress and Cancel. It doesn't need Homebrew, so it also works on macOS 14. Any failure
  installs nothing and leaves the previous state as it was. Homebrew stays fully supported.
- **Tart updates, only when you ask**: **Check for Updates** in **Settings › General › Tart** looks
  up the latest Tart release. The managed copy updates with **Update to X** (running VMs keep their
  version; new commands use the new one), goes back with **Go Back to X** and can be removed with
  **Remove Managed Copy…**, which leaves VMs and images alone. A Homebrew Tart keeps being used:
  the check shows `brew upgrade openai/tools/tart` and offers **Install Managed Copy**. Settings
  also shows the line that puts the managed Tart on your own `PATH` and links Tart's FSL-1.1-ALv2
  license. `tartelette-mcp` uses the same Tart as the app, including the managed copy.

### Changed

- **MCP audit policy**: each known tool call produces one entry when the log is writable,
  including denials, invalid arguments and missing Tart. Unknown tools (protocol errors),
  transport errors and cancellation before execution are excluded. New entries retain time,
  client, operation, status, a validated VM name when available and result metadata. Client and
  VM names may be visible. Commands, stdin, file paths, contents and raw error details are omitted.
  This policy does not sanitize existing logs; a write failure does not alter the tool result.
- **Linux suspension**: available with a known Tart release of 2.42 or later and a valid machine
  identifier. Suspension requires evidence that the current process was launched with compatible
  `--suspendable` options. Resuming requires keyboard, pointer and trackpad to remain enabled.

- **Build output**: `make` now builds into `build.noindex/` instead of `build/`. Spotlight
  doesn't index folders ending in `.noindex`, so local builds no longer appear as extra copies
  of Tartelette in app search. `make clean` also removes the old `build/` folder.
- **Privacy**: Tartelette now connects to GitHub, but only when you press **Check for Updates**,
  **Install** or **Update**. There's still no telemetry, analytics or automatic update check.

### Fixed

- **Suspend the current process**: a saved profile change cannot enable suspension for an
  already-running VM, and VMs without evidence of a compatible launch stay ineligible.
- **Clipboard options for one launch**: the selected engine remains attached to that process
  even when the options are not remembered; later profile edits apply to the next launch.
- **Environment refresh**: listings from a replaced Tart client are discarded before applying
  the active environment's inventory or reconnecting guest services.
- **File copy results**: files with leading dots are handled and partial moves are reported
  as failures instead of success.
- **Guest-agent recovery**: a recovered clipboard session restores its endpoint and allows
  guest metrics to resume.
- **Linux clipboard**: non-file URLs retain their text representation, and change detection
  covers content beyond the first 64 KiB.
- **Tart 2.43 serial console**: mutually exclusive serial options are resolved in command
  generation, including options read from older profiles.
- **Window resizing**: on Tart 2.41 or later, Automatic cannot clear an explicit on/off value;
  the UI requires an explicit choice and verifies the value read back. Unknown versions use
  the same restriction.
- **Preserve display density**: an existing macOS pixel density is carried as `@ppi` only with
  a known Tart release of 2.43 or later; unsupported edits are blocked. CPU-only and memory-only
  changes do not rewrite the display.
- **Replace Tart at the same path**: rechecking the installation refreshes its version and
  capabilities even when its executable path has not changed.
- **Console identity**: sessions are invalidated across inventory changes, renames and VM
  replacement instead of following a reused name.
- **Activity**: a progress status no longer duplicates the same output line.
- **Linux CPU metrics**: guest time already included in user/nice is no longer counted twice.
- **Image list**: only equivalent tag/digest references are deduplicated; unrelated digest-only
  images remain visible.
- **Terminal with the app's Tart**: **Open Terminal** and **Open SSH Session** put the directory of
  the Tart the app uses first on `PATH` and preserve its effective `TART_HOME`, so the window
  uses the same executable and VM inventory, including names shared by different inventories.
- **Softnet hints**: the messages shown when Softnet is missing now say
  `brew install openai/tools/softnet` instead of `brew install cirruslabs/cli/softnet`.

## [1.0.0] - 2026-10-09

First public release. Requires an Apple silicon Mac with macOS 14 Sonoma or later and Tart 2.27
or later.

### Added

- **Every Tart command in a GUI**: create (Cirrus Labs images, macOS IPSW, empty Linux VMs),
  clone, run with every `tart run` option (display and VNC modes, shared/bridged/Softnet/host-only
  networking, shared folders, extra disks, root disk options, Rosetta, nested virtualization,
  serial console, devices, first-boot provisioning), set, list, IP, exec, pull, push, login,
  logout, import, export, prune, rename, stop, suspend and delete. Each sheet shows the equivalent
  `tart …` command.
- **VM lifecycle**: VMs keep running when the app quits, graceful shutdown requests, and VMs
  started from Terminal are detected and controlled like the app's own.
- **Live metrics**: this Mac's CPU, memory, pressure, swap and thermal state; per-VM CPU (guest
  vs Tart), memory, disk I/O and power; guest CPU, load, memory, disk and uptime through the Tart
  Guest Agent.
- **Two-way clipboard bridge**: text, rich text (RTF/HTML), images and files or folders between
  the Mac and macOS or Linux guests, live or manual, with SHA-256-verified transfers and echo
  protection. Drop files on a VM to copy them to its Desktop.
- **Storage overview**: TART_HOME usage, per-VM allocation, cache breakdown and pruning.
- **Registries**: log in and out, and see which credentials Tart will use.
- **Mac integration**: Liquid Glass app icon, menu bar extra, Dock badge, menu and download
  progress, notifications for long jobs, keyboard shortcuts, open at login, and a single running
  copy at a time.
- **Tart setup help**: when Tart is missing, the app shows the install command that works on this
  Mac (Homebrew with formula trust on macOS 15 or later, Tart's release download on macOS 14) and
  can run it in Terminal.
- **Clipboard permission notice**: on macOS 15.4 or later, the **Clipboard & Files** tab explains
  when macOS asks before, or refuses, letting Tartelette read what you copy, with a shortcut to
  the setting.
- **Distribution**: drag-to-install disk image and zip with SHA-256 checksums, `make package` and
  `make release` targets, and continuous integration for builds and tests.

[Unreleased]: https://github.com/lacrimae0rerum/tartelette/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/lacrimae0rerum/tartelette/releases/tag/v1.1.0
[1.0.0]: https://github.com/lacrimae0rerum/tartelette/releases/tag/v1.0.0
