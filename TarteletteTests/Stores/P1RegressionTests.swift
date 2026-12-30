import Darwin
import Foundation
import Testing
import TarteletteKit

@testable import Tartelette

/// Regression tests for the P1 findings of the 30 Dec 2026 audit
/// (docs/audits/2026-12-30-tartelette.md), with the expectations of the diagnostic patch
/// (docs/audits/2026-12-30-probes.patch) inverted:
/// 01 `Suspend` needs evidence that the running process was launched with `--suspendable`;
/// 02 the clipboard engine chosen for one launch governs that process, not the saved profile;
/// 04 a listing of a replaced client is discarded, and waits end on the current environment.
///
/// A fake `tart` shell script stands in for Tart: no real VM is started or suspended, no
/// network is reached, and `tart run` is a process holding the VM configuration lock.
@MainActor
@Suite("P1: suspend evidence, launch engines, current-environment listings")
struct P1RegressionTests {
  // MARK: Fixtures

  /// One `TART_HOME` inventory holding one macOS VM named after the inventory's basename.
  private func makeInventory(_ root: URL, name: String) throws -> URL {
    let home = root.appendingPathComponent(name, isDirectory: true)
    let vm = home.appendingPathComponent("vms/\(name)", isDirectory: true)
    try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: true)
    try #"{"os":"darwin","cpuCount":4,"memorySize":8589934592}"#.write(
      to: vm.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    return home
  }

  /// A `tart` that lists the VM of `$TART_HOME` ("running" while a `running` file exists,
  /// blocked while a `gate` file exists, failing on a `fail` file) and fakes `run` with a
  /// 30 s process that holds the same Darwin fcntl lock as Tart.
  private func writeFakeTart(_ exe: URL) throws {
    try #"""
    #!/bin/sh
    case "$1" in
      list)
        if [ -f "$TART_HOME/fail" ]; then echo "fake failure" >&2; exit 1; fi
        name=$(basename "$TART_HOME")
        state=stopped
        [ -f "$TART_HOME/running" ] && state=running
        touch "$TART_HOME/listed"
        i=0; while test -f "$TART_HOME/gate" && test "$i" -lt 200; do sleep 0.02; i=$((i+1)); done
        printf '[{"Name":"%s","State":"%s","Source":"local"}]\n' "$name" "$state" ;;
      run)
        touch "$TART_HOME/running"
        exec /usr/bin/perl -e '
          use Fcntl qw(F_SETLK F_WRLCK SEEK_SET);
          open(my $fh, "+<", $ARGV[0]) or die $!;
          my $lock = pack("q q l s s", 0, 0, 0, F_WRLCK, SEEK_SET);
          fcntl($fh, F_SETLK, $lock) or die $!;
          sleep 30;
        ' "$TART_HOME/vms/$2/config.json" ;;
      --version) echo 2.43.0 ;;
      *) echo '{}' ;;
    esac
    """#.write(to: exe, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
  }

  private func makeLibrary(
    directory: URL, executable: URL, tartHome: URL, defaults: UserDefaults
  ) -> (
    context: TartContext, library: VMLibrary, profiles: RunProfileStore, clipboard: ClipboardCenter, settings: AppSettings
  ) {
    let settings = AppSettings(defaults: defaults, secrets: MemorySecretStore())
    settings.tartExecutablePath = executable.path
    settings.tartHome = tartHome.path
    let context = TartContext()
    context.reload(settings: settings)
    let profiles = RunProfileStore(
      fileURL: directory.appendingPathComponent("profiles.json"), defaultEngine: { .bridge })
    let agents = AgentAccessStore(paths: .init(applicationSupport: directory, logs: directory)) { context.paths }
    let library = VMLibrary(
      context: context, settings: settings, profiles: profiles, agents: agents,
      jobs: JobCenter(context: context, settings: settings), navigation: NavigationModel())
    let clipboard = ClipboardCenter(
      context: context, settings: settings, profiles: profiles, library: library, navigation: NavigationModel())
    return (context, library, profiles, clipboard, settings)
  }

  private func temporaryFiles() throws -> (directory: URL, defaults: UserDefaults, id: String) {
    let id = "p1." + UUID().uuidString
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (directory, UserDefaults(suiteName: id)!, id)
  }

  /// Kills the fake `tart run` processes a test launched, so no `sleep` outlives it.
  private func killLaunchedProcesses(_ library: VMLibrary) {
    for process in library.launched.values where process.isRunning { kill(process.pid, SIGTERM) }
  }

  // MARK: 01 · Suspend needs evidence of a suspendable launch

  @Test func suspendNeedsEvidenceOfASuspendableLaunch() async throws {
    let fm = FileManager.default
    let (directory, defaults, id) = try temporaryFiles()
    defer {
      defaults.removePersistentDomain(forName: id)
      try? fm.removeItem(at: directory)
    }
    let home = try makeInventory(directory, name: "Mac01")
    let exe = directory.appendingPathComponent("tart")
    try writeFakeTart(exe)
    try Data().write(to: home.appendingPathComponent("running"))  // started outside the app
    let (context, library, profiles, _, settings) = makeLibrary(
      directory: directory, executable: exe, tartHome: home, defaults: defaults)
    defer { killLaunchedProcesses(library) }

    await library.refresh()
    try #require(library.isRunning("Mac01") && library.os(of: "Mac01") == .macOS)
    #expect(!library.canSuspend("Mac01"))

    // Inverted probe: a profile that enables “Suspendable” doesn't describe the running
    // process, so the action must stay disabled (Tart would otherwise kill the VM).
    profiles.update("Mac01") { $0.options.suspendable = true }
    #expect(!library.canSuspend("Mac01"))

    // The evidence is a launch this app performs with the option on.
    try fm.removeItem(at: home.appendingPathComponent("running"))
    await library.refresh()
    library.start("Mac01")
    let process = try #require(library.launched["Mac01"])
    try await Task.sleep(for: .milliseconds(300))
    await library.refresh()
    #expect(library.canSuspend("Mac01"))

    // Another inventory can have a running VM with the very same name.
    let other = try makeInventory(directory.appendingPathComponent("other"), name: "Mac01")
    try Data().write(to: other.appendingPathComponent("running"))
    settings.tartHome = other.path
    context.reload(settings: settings)
    await library.refreshAndWait()
    #expect(library.isRunning("Mac01"))
    #expect(library.launched["Mac01"] == nil)
    #expect(!library.canSuspend("Mac01"))
    settings.tartHome = home.path
    context.reload(settings: settings)
    await library.refreshAndWait()
    #expect(library.canSuspend("Mac01"))

    // A replacement directory hasn't inherited the lock of the process we launched.
    let config = home.appendingPathComponent("vms/Mac01/config.json")
    try Data(contentsOf: config).write(to: config, options: .atomic)
    #expect(process.isRunning)
    #expect(!library.canSuspend("Mac01"))

    // The evidence dies with the process: the listing and the profile haven't changed.
    kill(process.pid, SIGKILL)
    try await Task.sleep(for: .milliseconds(400))
    #expect(!library.canSuspend("Mac01"))
  }

  // MARK: 02 · The engine of each launch governs that process

  @Test func theClipboardEngineOfALaunchOutlivesTheProfile() async throws {
    let fm = FileManager.default
    let (directory, defaults, id) = try temporaryFiles()
    defer {
      defaults.removePersistentDomain(forName: id)
      try? fm.removeItem(at: directory)
    }
    let home = try makeInventory(directory, name: "Mac02")
    let exe = directory.appendingPathComponent("tart")
    try writeFakeTart(exe)
    let (_, library, profiles, clipboard, _) = makeLibrary(
      directory: directory, executable: exe, tartHome: home, defaults: defaults)
    defer { killLaunchedProcesses(library) }
    await library.refresh()

    // One launch with Off and no Remember: the profile still says bridge…
    library.start("Mac02", options: profiles.profile(for: "Mac02").options, clipboardEngine: .off)
    let firstProcess = try #require(library.launched["Mac02"])
    try await Task.sleep(for: .milliseconds(300))
    await library.refresh()
    #expect(profiles.profile(for: "Mac02").clipboardEngine == .bridge)
    #expect(library.launchedOptions["Mac02"]?.noClipboard == true)
    // …but the engine in effect for the process is Off (inverted probe).
    #expect(clipboard.engine(for: "Mac02") == .off)

    // So the bridge must not start, even with the agent at hand and live sync on.
    let state = clipboard.state(for: "Mac02")
    state.agentStatus = .available(user: "tester", isRoot: false)
    state.route = .agent
    state.liveSyncEnabled = true
    clipboard.updateSession(for: "Mac02")
    #expect(clipboard.activeSessionCount == 0)
    #expect(!state.isSyncing)

    // The other direction: a remembered Off profile with one launch on the bridge.
    kill(firstProcess.pid, SIGTERM)
    _ = await firstProcess.waitForExit()
    profiles.update("Mac02") { $0.clipboardEngine = .off }
    try fm.removeItem(at: home.appendingPathComponent("running"))
    await library.refreshAndWait()
    try #require(!library.isRunning("Mac02"))
    library.start("Mac02", options: profiles.profile(for: "Mac02").options, clipboardEngine: .bridge)
    let second = try #require(library.launched["Mac02"])
    try #require(second !== firstProcess)
    #expect(clipboard.engine(for: "Mac02") == .bridge)
    #expect(library.launchedOptions["Mac02"]?.noClipboard == true)

    // With no override the remembered engine applies to the next launch.
    for _ in 0..<100 where !fm.fileExists(atPath: home.appendingPathComponent("running").path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    kill(second.pid, SIGTERM)
    _ = await second.waitForExit()
    try fm.removeItem(at: home.appendingPathComponent("running"))
    await library.refreshAndWait()
    try #require(!library.isRunning("Mac02"))
    library.start("Mac02", options: profiles.profile(for: "Mac02").options)
    #expect(clipboard.engine(for: "Mac02") == .off)
  }

  @Test func reopeningWhileTheVMRunsPreservesOffWithoutEnablingSuspend() async throws {
    let (directory, defaults, id) = try temporaryFiles()
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: directory)
    }
    let name = "Reopened"
    let home = try makeInventory(directory, name: name)
    let exe = directory.appendingPathComponent("tart")
    try writeFakeTart(exe)
    let first = makeLibrary(directory: directory, executable: exe, tartHome: home, defaults: defaults)
    defer { killLaunchedProcesses(first.library) }
    await first.library.refresh()
    first.profiles.update(name) { $0.options.suspendable = true }
    first.library.start(name, options: first.profiles.profile(for: name).options, clipboardEngine: .off)
    let process = try #require(first.library.launched[name])
    for _ in 0..<100 where first.library.pid(of: name) != process.pid {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(first.library.pid(of: name) == process.pid)

    let reopened = makeLibrary(directory: directory, executable: exe, tartHome: home, defaults: defaults)
    await reopened.library.refresh()
    try #require(reopened.library.isRunning(name))
    #expect(reopened.profiles.profile(for: name).clipboardEngine == .bridge)
    try #require(reopened.clipboard.engine(for: name) == .off)
    #expect(!reopened.library.canSuspend(name))
    let state = reopened.clipboard.state(for: name)
    state.agentStatus = .available(user: "tester", isRoot: false)
    state.route = .agent
    reopened.clipboard.updateSession(for: name)
    #expect(!state.isSyncing)
    defaults.set(["\(process.pid)/0": "bridge"], forKey: "launchClipboardEngines")
    #expect(reopened.settings.recordedClipboardEngine(for: process.pid) == nil)
    #expect(reopened.clipboard.engine(for: name) == .off)
  }

  // MARK: 04 · Listings of the environment that is current

  @Test func staleClientListingsAreDiscardedAndWaitsUseTheCurrentClient() async throws {
    let fm = FileManager.default
    let (directory, defaults, id) = try temporaryFiles()
    defer {
      defaults.removePersistentDomain(forName: id)
      try? fm.removeItem(at: directory)
    }
    let homeA = try makeInventory(directory, name: "A")
    let homeB = try makeInventory(directory, name: "B")
    let exe = directory.appendingPathComponent("tart")
    try writeFakeTart(exe)
    let (context, library, _, _, settings) = makeLibrary(
      directory: directory, executable: exe, tartHome: homeA, defaults: defaults)

    await library.refresh()
    try #require(library.vms.map(\.name) == ["A"])

    // The probe's reproduction: block A's `list` in flight, switch to B, ask for a refresh.
    try Data().write(to: homeA.appendingPathComponent("gate"))
    try fm.removeItem(at: homeA.appendingPathComponent("listed"))
    let staleRefresh = Task { await library.refresh() }
    for _ in 0..<100 {
      if fm.fileExists(atPath: homeA.appendingPathComponent("listed").path) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(library.isRefreshing)
    settings.tartHome = homeB.path
    context.reload(settings: settings)
    await library.refresh()  // coalesces into the blocked one
    let wait = Task { await library.refreshAndWait() }
    try await Task.sleep(for: .milliseconds(80))
    try fm.removeItem(at: homeA.appendingPathComponent("gate"))
    await staleRefresh.value
    await wait.value

    // Inverted probe: A's late listing never lands; the wait ends on B's inventory.
    #expect(library.vms.map(\.name) == ["B"])
    #expect(context.paths.home.lastPathComponent == "B")
    await library.refresh()
    #expect(library.vms.map(\.name) == ["B"])

    // A rapid change back switches the inventory again instead of answering with A's client.
    settings.tartHome = homeA.path
    context.reload(settings: settings)
    await library.refreshAndWait()
    #expect(library.vms.map(\.name) == ["A"])

    // A failing current client still completes the wait, with an error and without looping.
    try Data().write(to: homeB.appendingPathComponent("fail"))
    settings.tartHome = homeB.path
    context.reload(settings: settings)
    await library.refreshAndWait()
    #expect(library.vms.isEmpty)
    #expect(library.lastError != nil)
    #expect(library.listedClient === context.client)
    try fm.removeItem(at: homeB.appendingPathComponent("fail"))
    await library.refreshAndWait()
    #expect(library.vms.map(\.name) == ["B"])
  }
}
