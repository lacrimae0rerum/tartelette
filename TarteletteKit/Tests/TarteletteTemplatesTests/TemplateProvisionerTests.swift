import Foundation
import TarteletteCLI
import TarteletteCore
import Testing

@testable import TarteletteTemplates

@Suite("Template provisioner")
struct TemplateProvisionerTests {
  static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIProvisionerKey tartelette"
  static let readyOutput = """
    ==> Authorizing Tartelette's SSH key
    ==> Installing Docker Engine
    ==> Starting Docker
    Docker 29.9.1
    TARTELETTE_TEMPLATE_READY user=admin

    """

  // MARK: Creating

  @Test func createClonesStartsHeadlessWaitsForTheAgentAndRunsTheRecipe() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)

    let result = try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(result == TemplateProvisioning(user: "admin", kubeconfig: nil))
    let calls = harness.tart.calls.filter { $0 != "list" }
    #expect(calls.first == "clone \(LinuxTemplate.baseImageReference) dev")
    // A readiness probe can log before the detached run process gets scheduled.
    let runs = calls.filter { $0.hasPrefix("run dev ") }
    #expect(runs.count == 1)
    #expect(runs.first?.contains("--no-graphics") == true)
    #expect(calls.dropLast().last == "exec dev ready")
    #expect(calls.last == "exec dev recipe docker key=\(Self.key)")
    #expect(harness.events.phases == [.cloning, .starting, .waitingForGuestAgent, .provisioning])
    #expect(harness.events.progress == [0, 0.4, 1])
    #expect(harness.events.lines.contains("==> Installing Docker Engine"))
    // `tart run` logs where the app looks for it, so the app adopts the VM.
    let log = try String(contentsOf: harness.logs.appendingPathComponent("dev.log"), encoding: .utf8)
    #expect(log.contains("booting dev"))
  }

  @Test func k3sReturnsTheGuestKubeconfig() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    let kubeconfig = "apiVersion: v1\nclusters:\n- cluster:\n    server: https://127.0.0.1:6443\n  name: default\n"
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "==> Installing k3s\nTARTELETTE_TEMPLATE_READY user=admin\n")
    try harness.tart.setFlag("kubeconfig", kubeconfig)

    let result = try await harness.provisioner.create(.k3s, named: "cluster", authorizedKey: Self.key, events: harness.events.record)

    #expect(result == TemplateProvisioning(user: "admin", kubeconfig: kubeconfig))
    #expect(harness.tart.calls.contains("exec cluster recipe k3s key=\(Self.key)"))
    #expect(harness.tart.calls.last == "exec cluster kubeconfig")
    #expect(harness.events.phases.last == .readingKubeconfig)
  }

  @Test func canLeaveKubeconfigInTheGuest() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "TARTELETTE_TEMPLATE_READY user=admin\n")
    let result = try await harness.provisioner.provision(.k3s, vm: "cluster", authorizedKey: Self.key, includeKubeconfig: false)
    #expect(result.kubeconfig == nil)
    #expect(!harness.tart.calls.contains("exec cluster kubeconfig"))
  }

  // MARK: Failures

  @Test func fakeAgentCannotAnswerBeforeBoot() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.addVM("dev")
    try harness.tart.setFlag("agent-answers")
    await #expect(throws: TartError.self) {
      try await harness.tart.client.execute(.exec(ExecOptions(name: "dev", command: ["true"])))
    }
    #expect(harness.tart.calls == ["exec dev not-ready"])
  }

  @Test func cloneFailureStopsBeforeStarting() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("clone-fails")

    await #expect {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key)
    } throws: { error in
      (error as? TartError)?.message.contains("no space left on device") == true
    }
    #expect(!harness.tart.calls.contains { $0.hasPrefix("run") })
  }

  @Test func cancellingDuringTheCloneIsACancellationNotAFailure() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("clone-hangs")

    let task = Task { try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key) }
    try await Task.sleep(for: .milliseconds(500))
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!harness.tart.calls.contains { $0.hasPrefix("run") })
  }

  @Test func startFailureCarriesTheEndOfTheLog() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("run-fails")

    await #expect {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key)
    } throws: { error in
      guard case .startFailed(let vm, let tail) = error as? TemplateProvisionError else { return false }
      return vm == "dev" && tail.contains("the virtual machine failed to start")
    }
    #expect(!harness.tart.calls.contains { $0.contains("recipe") })
  }

  @Test func aGuestAgentThatNeverAnswersTimesOut() async throws {
    let harness = try Harness(timing: .init(guestAgent: .seconds(1), pollInterval: .milliseconds(200)))
    defer { harness.remove() }

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key)
    }
    #expect(error == .guestAgentTimeout(vm: "dev", seconds: 1))
    #expect(error?.localizedDescription.contains("guest agent") == true)
    #expect(!harness.tart.calls.contains { $0.contains("recipe") || $0.hasPrefix("delete") || $0.hasPrefix("stop") })
  }

  @Test func aFailedRecipeCarriesItsErrorAndKeepsTheVM() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "==> Installing Docker Engine\n")
    try harness.tart.setFlag("recipe-stderr", "E: Could not get lock /var/lib/dpkg/lock-frontend\n")
    try harness.tart.setFlag("recipe-exit", "100")

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key)
    }
    guard case .recipeFailed(let vm, let exitCode, let message) = error else {
      Issue.record("unexpected \(String(describing: error))")
      return
    }
    #expect(vm == "dev" && exitCode == 100)
    #expect(message.contains("Could not get lock"))
    #expect(error?.localizedDescription.contains("Could not get lock") == true)
    #expect(!harness.tart.calls.contains { $0.hasPrefix("delete") || $0.hasPrefix("stop") })
  }

  @Test func aRecipeThatExitsWithoutTheReadyLineIsIncomplete() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "==> Installing Docker Engine\n")

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key)
    }
    #expect(error == .recipeIncomplete(vm: "dev"))
  }

  @Test func aRecipeThatHangsTimesOutAndIsCancelled() async throws {
    let harness = try Harness(timing: .init(recipe: .seconds(1), recipeStop: .milliseconds(300)))
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-hangs")

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key, events: harness.events.record)
    }
    let started = try #require(harness.events.recipeStart)
    #expect(error == .recipeTimedOut(vm: "dev", seconds: 1, localStop: .stopped))
    #expect(ContinuousClock.now - started < .seconds(10))
    try await Task.sleep(for: .milliseconds(300))
    #expect(!harness.tart.isAlive("recipe"))
  }

  /// Finding 20: a child that ignores SIGINT can't be left behind. The timeout isn't reported
  /// until the local process is confirmed gone — SIGTERM here — and the error says separately
  /// that the recipe's side inside the guest is unknown.
  @Test func aRecipeThatIgnoresInterruptIsForceTerminatedBeforeTheTimeoutIsReported() async throws {
    let harness = try Harness(timing: .init(recipe: .seconds(1), recipeStop: .milliseconds(300)))
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-hangs")
    try harness.tart.setFlag("recipe-ignores-int")

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key, events: harness.events.record)
    }
    let started = try #require(harness.events.recipeStart)
    guard case .recipeTimedOut(let vm, let seconds, let localStop) = error else {
      Issue.record("unexpected \(String(describing: error))")
      return
    }
    #expect(vm == "dev" && seconds == 1)
    #expect(localStop == .forced)
    // No orphan, and the wait stays bounded.
    #expect(!harness.tart.isAlive("recipe"))
    #expect(ContinuousClock.now - started < .seconds(5))
    // The local end and the recipe inside the guest are reported as different things.
    #expect(error?.localizedDescription.contains("terminated") == true)
    #expect(error?.localizedDescription.contains("inside the guest") == true)
    // The VM is never deleted.
    #expect(!harness.tart.calls.contains { $0.hasPrefix("delete") || $0.hasPrefix("stop") })
  }

  /// Finding 20, the cancellation side: cancelling the provisioning ends a recipe process that
  /// ignores SIGINT instead of abandoning it.
  @Test func cancellingTheRecipeEndsALocalProcessThatIgnoresInterrupt() async throws {
    let harness = try Harness(timing: .init(recipe: .seconds(30), recipeStop: .milliseconds(300)))
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-hangs")
    try harness.tart.setFlag("recipe-ignores-int")

    let task = Task { try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key) }
    defer { task.cancel() }
    let running = try await harness.tart.waitForRecipe()
    #expect(running)
    let started = ContinuousClock.now
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!harness.tart.isAlive("recipe"))
    #expect(ContinuousClock.now - started < .seconds(5))
  }

  @Test func anUnreadableKubeconfigIsReported() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "TARTELETTE_TEMPLATE_READY user=admin\n")

    let error = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.k3s, named: "cluster", authorizedKey: Self.key)
    }
    guard case .kubeconfigUnreadable(let vm, let detail) = error else {
      Issue.record("unexpected \(String(describing: error))")
      return
    }
    #expect(vm == "cluster" && detail.contains("No such file"))
  }

  // MARK: Provisioning an existing VM again

  @Test func provisioningAgainStartsAStoppedVMWithoutCloning() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.addVM("dev")
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)

    let result = try await harness.provisioner.provision(.docker, vm: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(result.user == "admin")
    #expect(!harness.tart.calls.contains { $0.hasPrefix("clone") })
    #expect(harness.tart.calls.contains { $0.hasPrefix("run dev") })
    #expect(harness.events.phases == [.starting, .waitingForGuestAgent, .provisioning])
  }

  @Test func provisioningAgainLeavesARunningVMAsItIs() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.addVM("dev", state: "running")
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)

    _ = try await harness.provisioner.provision(.docker, vm: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(!harness.tart.calls.contains { $0.hasPrefix("run") })
    #expect(harness.events.phases == [.waitingForGuestAgent, .provisioning])
  }
}

/// A provisioner wired to a `FakeTart` in a temporary folder.
private struct Harness {
  let root: URL
  let tart: FakeTart
  let provisioner: TemplateProvisioner
  let events = EventRecorder()
  var logs: URL { root.appendingPathComponent("logs") }

  init(timing: TemplateProvisioner.Timing = .init(guestAgent: .seconds(5), pollInterval: .milliseconds(100))) throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("tartelette-templates-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    tart = try FakeTart(in: root)
    provisioner = TemplateProvisioner(
      client: tart.client, logDirectory: root.appendingPathComponent("logs"), timing: timing)
  }

  func remove() {
    tart.killLeftovers()
    try? FileManager.default.removeItem(at: root)
  }
}

private final class EventRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [TemplateProvisioner.Event] = []

  // The recipe deadline excludes cloning, boot and guest-agent polling.
  private var provisioningStarted: ContinuousClock.Instant?
  var recipeStart: ContinuousClock.Instant? { lock.withLock { provisioningStarted } }

  var record: @Sendable (TemplateProvisioner.Event) -> Void {
    { [self] event in
      lock.withLock {
        if case .phase(.provisioning) = event { provisioningStarted = .now }
        events.append(event)
      }
    }
  }

  private var all: [TemplateProvisioner.Event] { lock.withLock { events } }

  var phases: [TemplateProvisioner.Phase] {
    all.compactMap { if case .phase(let phase) = $0 { phase } else { nil } }
  }

  var progress: [Double] {
    all.compactMap { if case .progress(let fraction) = $0 { fraction } else { nil } }
  }

  var lines: [String] {
    all.compactMap { if case .line(let text, _) = $0 { text } else { nil } }
  }
}
