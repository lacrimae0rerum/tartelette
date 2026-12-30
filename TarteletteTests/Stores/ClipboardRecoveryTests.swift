import Foundation
import TarteletteKit
import Testing
@testable import Tartelette

/// Regression test for audit finding 06 (docs/audits/2026-12-30-tartelette.md): a live session
/// that loses and regains the guest must restore the endpoint — and with it guest metrics —
/// without starting anything on its own.
@MainActor @Suite struct ClipboardRecoveryTests {
  @Test func sessionRecoveryRestoresEndpointWithoutStartingAnything() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let id = "fix." + UUID().uuidString
    let defaults = UserDefaults(suiteName: id)!
    defer { defaults.removePersistentDomain(forName: id); try? fm.removeItem(at: dir) }
    let dest = dir.appendingPathComponent("A/vms/A")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    try #"{"os":"darwin","cpuCount":4,"memorySize":8589934592}"#.write(
      to: dest.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("tart")
    try #"""
    #!/bin/sh
    case "$1" in
      list) printf '[{"Name":"A","State":"running","Source":"local"}]\n' ;;
      --version) echo 2.43.0 ;;
      *) echo '{}' ;;
    esac
    """#.write(to: exe, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
    let settings = AppSettings(defaults: defaults, secrets: MemorySecretStore())
    settings.tartExecutablePath = exe.path
    settings.tartHome = dir.appendingPathComponent("A").path
    let ctx = TartContext()
    ctx.reload(settings: settings)
    let profiles = RunProfileStore(fileURL: dir.appendingPathComponent("profiles.json")) { .bridge }
    let agents = AgentAccessStore(paths: .init(applicationSupport: dir, logs: dir)) { ctx.paths }
    let library = VMLibrary(
      context: ctx, settings: settings, profiles: profiles, agents: agents,
      jobs: JobCenter(context: ctx, settings: settings), navigation: NavigationModel())
    await library.refresh()
    let center = ClipboardCenter(
      context: ctx, settings: settings, profiles: profiles, library: library, navigation: NavigationModel())

    let state = center.state(for: "A")
    state.route = .agent
    state.agentStatus = .available(user: "tester", isRoot: false)
    #expect(center.endpoint(for: "A") != nil)

    // The live session loses the guest…
    ClipboardCenter.apply(.guestStatus(.unavailable(reason: "temporary")), to: state)
    #expect(center.endpoint(for: "A") == nil)

    // …and gets it back: the endpoint (and with it guest metrics) is restored.
    ClipboardCenter.apply(.guestStatus(.available(user: "tester", isRoot: false)), to: state)
    #expect(center.endpoint(for: "A") != nil)

    // Restoring never starts anything on its own.
    #expect(!state.isSyncing)

    // A stale reply around a session the user disabled (Off) must not resurrect syncing either.
    state.liveSyncEnabled = false
    ClipboardCenter.apply(.guestStatus(.unavailable(reason: "cut")), to: state)
    ClipboardCenter.apply(.guestStatus(.available(user: "tester", isRoot: false)), to: state)
    #expect(center.endpoint(for: "A") != nil)
    #expect(!state.isSyncing)
  }
}
