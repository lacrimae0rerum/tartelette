import Foundation
import TarteletteCLI
import TarteletteCore
import Testing

@testable import TarteletteTemplates

/// The creation flow the New VM sheet drives: the template the user picked explicitly is the
/// recipe that runs, progress arrives as events, cancelling stops the running step, and a failed
/// or cancelled set-up is recovered by provisioning the *same* VM again — it is never deleted.
@Suite("Template creation flow")
struct TemplateCreationFlowTests {
  static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFlowKey tartelette"
  static let readyOutput = """
    ==> Authorizing Tartelette's SSH key
    ==> Installing Docker Engine
    TARTELETTE_TEMPLATE_READY user=admin

    """
  /// The admin kubeconfig as the guest's recipe writes it: the server is the guest's own
  /// loopback, so the cluster answers inside the VM and nothing is exposed on the host.
  static let kubeconfig = """
    apiVersion: v1
    clusters:
    - cluster:
        server: https://127.0.0.1:6443
      name: default

    """

  // MARK: Explicit selection

  @Test("the recipe that runs is the template that was selected", arguments: [LinuxTemplate.docker, LinuxTemplate.k3s])
  func selectionDrivesTheRecipe(template: LinuxTemplate) async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)
    if template == .k3s { try harness.tart.setFlag("kubeconfig", Self.kubeconfig) }

    _ = try await harness.provisioner.create(template, named: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(harness.tart.calls.first { $0 != "list" } == "clone \(LinuxTemplate.baseImageReference) dev")
    #expect(harness.tart.calls.contains("exec dev recipe \(template.rawValue) key=\(Self.key)"))
    #expect(harness.events.phases.last == (template == .k3s ? .readingKubeconfig : .provisioning))
    // Docker exposes nothing to read from the guest; k3s reads its kubeconfig.
    #expect(harness.tart.calls.contains("exec dev kubeconfig") == (template == .k3s))
  }

  // MARK: Progress

  @Test("clone progress is reported before the recipe starts")
  func cloneProgressIsReportedBeforeTheRecipeStarts() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)

    _ = try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(harness.events.progress == [0, 0.4, 1])
    let sequence = harness.events.sequence
    let cloneDone = sequence.firstIndex(of: .progress(1))
    let recipeStart = sequence.firstIndex(of: .phase(.provisioning))
    #expect(cloneDone != nil && recipeStart != nil && cloneDone! < recipeStart!)
  }

  // MARK: Staying private

  @Test("the VM runs headless and the kubeconfig only answers inside the guest")
  func theVMRunsHeadlessAndTheKubeconfigOnlyAnswersInsideTheGuest() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stdout", "==> Installing k3s\nTARTELETTE_TEMPLATE_READY user=admin\n")
    try harness.tart.setFlag("kubeconfig", Self.kubeconfig)

    let result = try await harness.provisioner.create(.k3s, named: "cluster", authorizedKey: Self.key, events: harness.events.record)

    // Headless: no window, no bridged or forwarded port on the host.
    let run = harness.tart.calls.first { $0.hasPrefix("run cluster") }
    #expect(run?.contains("--no-graphics") == true)
    #expect(run?.contains("--no-clipboard") == true)
    #expect(run?.contains("--net-bridged") != true)
    // The cluster answers at the guest's own loopback, not on this Mac.
    #expect(result.kubeconfig == Self.kubeconfig)
    #expect(result.kubeconfig?.contains("server: https://127.0.0.1:6443") == true)
  }

  // MARK: Cancellation and recovery

  @Test("cancelling during the recipe keeps the VM for another attempt")
  func cancellingDuringTheRecipeKeepsTheVMForAnotherAttempt() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-hangs")

    let task = Task {
      try await harness.provisioner.create(.docker, named: "dev", authorizedKey: Self.key, events: harness.events.record)
    }
    // Cancel mid-recipe, not on a clock: wait until the recipe is actually running first.
    let deadline = ContinuousClock.now + .seconds(20)
    while !harness.tart.calls.contains(where: { $0.hasPrefix("exec dev recipe") }) && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
    // A cancellation is not a failure: nothing is stopped or deleted.
    #expect(!harness.tart.calls.contains { $0.hasPrefix("delete") || $0.hasPrefix("stop") })
    try await Task.sleep(for: .milliseconds(300))
    #expect(!harness.tart.isAlive("recipe"))

    // Recovery continues on the same VM: no second clone, and the recipe isn't restarted from zero.
    try harness.tart.setFlag("recipe-hangs", nil)
    try harness.tart.setFlag("recipe-stdout", Self.readyOutput)
    let result = try await harness.provisioner.provision(.docker, vm: "dev", authorizedKey: Self.key, events: harness.events.record)

    #expect(result == TemplateProvisioning(user: "admin"))
    #expect(harness.tart.calls.filter { $0.hasPrefix("clone") }.count == 1)
  }

  @Test("a failed set-up is retried on the same VM and reads the kubeconfig again")
  func aFailedSetUpIsRetriedOnTheSameVM() async throws {
    let harness = try Harness()
    defer { harness.remove() }
    try harness.tart.setFlag("agent-answers")
    try harness.tart.setFlag("recipe-stderr", "E: Could not get lock /var/lib/dpkg/lock-frontend\n")
    try harness.tart.setFlag("recipe-exit", "100")

    let first = await #expect(throws: TemplateProvisionError.self) {
      try await harness.provisioner.create(.k3s, named: "cluster", authorizedKey: Self.key, events: harness.events.record)
    }
    guard case .recipeFailed(let vm, let exitCode, _) = first else {
      Issue.record("unexpected \(String(describing: first))")
      return
    }
    #expect(vm == "cluster" && exitCode == 100)
    #expect(!harness.tart.calls.contains { $0.hasPrefix("delete") || $0.hasPrefix("stop") })

    // The retry provisions the VM the failed attempt left behind: no clone, no second launch.
    try harness.tart.setFlag("recipe-exit", nil)
    try harness.tart.setFlag("recipe-stderr", nil)
    try harness.tart.setFlag("recipe-stdout", "==> Installing k3s\nTARTELETTE_TEMPLATE_READY user=admin\n")
    try harness.tart.setFlag("kubeconfig", Self.kubeconfig)
    let retryEvents = EventRecorder()
    let result = try await harness.provisioner.provision(
      .k3s, vm: "cluster", authorizedKey: Self.key, events: retryEvents.record)

    #expect(result == TemplateProvisioning(user: "admin", kubeconfig: Self.kubeconfig))
    #expect(harness.tart.calls.filter { $0.hasPrefix("clone") }.count == 1)
    #expect(harness.tart.calls.filter { $0.hasPrefix("run cluster") }.count == 1)
    // The VM the failed attempt left running is used as it is: no clone, no launch, no deletion.
    #expect(retryEvents.phases == [.waitingForGuestAgent, .provisioning, .readingKubeconfig])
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

  var record: @Sendable (TemplateProvisioner.Event) -> Void {
    { [self] event in lock.withLock { events.append(event) } }
  }

  private var all: [TemplateProvisioner.Event] { lock.withLock { events } }

  var sequence: [TemplateProvisioner.Event] { all }

  var phases: [TemplateProvisioner.Phase] {
    all.compactMap { if case .phase(let phase) = $0 { phase } else { nil } }
  }

  var progress: [Double] {
    all.compactMap { if case .progress(let fraction) = $0 { fraction } else { nil } }
  }
}
