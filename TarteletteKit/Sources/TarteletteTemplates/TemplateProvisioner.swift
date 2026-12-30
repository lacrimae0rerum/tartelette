import Foundation
import TarteletteCLI
import TarteletteCore
import TarteletteGuest

/// What a finished recipe reports.
public struct TemplateProvisioning: Sendable, Equatable {
  /// The guest user Tartelette's key was authorized for.
  public var user: String
  /// The k3s admin kubeconfig as the guest wrote it (server `https://127.0.0.1:6443`); nil for Docker.
  public var kubeconfig: String?

  public init(user: String, kubeconfig: String? = nil) {
    self.user = user
    self.kubeconfig = kubeconfig
  }
}

/// Why a template VM couldn't be set up. The VM is never deleted: it can be provisioned again.
public enum TemplateProvisionError: Error, Sendable, Equatable, LocalizedError {
  /// `tart run` exited while the VM was starting; `logTail` is the end of its log.
  case startFailed(vm: String, logTail: String)
  case guestAgentTimeout(vm: String, seconds: Int)
  /// The recipe exited non-zero; `message` is its error output.
  case recipeFailed(vm: String, exitCode: Int32, message: String)
  /// The recipe exceeded its deadline. `localStop` is how its local `tart exec` process was
  /// ended; whether the recipe stopped inside the guest isn't known.
  case recipeTimedOut(vm: String, seconds: Int, localStop: TartOperation.Stop)
  /// The recipe exited 0 without its ready line, e.g. because the connection to the guest dropped.
  case recipeIncomplete(vm: String)
  case localStopUnconfirmed
  case kubeconfigUnreadable(vm: String, detail: String)

  public var errorDescription: String? {
    switch self {
    case .startFailed(let vm, let logTail):
      logTail.isEmpty ? "“\(vm)” stopped while it was starting." : "“\(vm)” stopped while it was starting:\n\(logTail)"
    case .guestAgentTimeout(let vm, let seconds):
      "“\(vm)” started, but its guest agent didn't answer within \(Self.duration(seconds)). Template VMs need "
        + "the guest agent of \(LinuxTemplate.baseImageReference). Provision the VM again once it has booted."
    case .recipeFailed(let vm, let exitCode, let message):
      "Setting up “\(vm)” failed (exit code \(exitCode))"
        + (message.isEmpty ? "." : ":\n\(message)") + "\n\nThe VM was kept: provision it again or delete it."
    case .recipeTimedOut(let vm, let seconds, let localStop):
      Self.timedOutMessage(vm: vm, seconds: seconds, localStop: localStop)
    case .localStopUnconfirmed:
      "The setup command may still be running. Check both this Mac and the guest before another attempt."
    case .recipeIncomplete(let vm):
      "Setting up “\(vm)” stopped before it finished. Provision it again: it continues where it stopped."
    case .kubeconfigUnreadable(let vm, let detail):
      "k3s is running in “\(vm)”, but its kubeconfig couldn't be read: \(detail)"
    }
  }

  private static func duration(_ seconds: Int) -> String {
    seconds >= 120 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
  }

  /// The deadline message separates what was confirmed (the local `tart exec` was ended) from
  /// what wasn't (the recipe inside the guest): ending the local process doesn't reach the VM.
  private static func timedOutMessage(vm: String, seconds: Int, localStop: TartOperation.Stop) -> String {
    let local =
      switch localStop {
      case .stopped: "The local command stopped on request."
      case .forced: "The local command ignored the stop request and was terminated."
      case .stillRunning: "The local command didn't stop and may still be running."
      }
    return "Setting up “\(vm)” didn't finish within \(duration(seconds)). \(local) "
      + "Stopping the local command doesn't stop the recipe inside the guest: whether it ended "
      + "there is unknown. The VM was kept. Check its internet connection, then provision it "
      + "again: the recipe continues where it stopped."
  }
}

/// Creates a `LinuxTemplate` VM: clones the base image, starts it headless, waits for the guest
/// agent and runs the template's recipe through `tart exec`. The VM is left running.
public struct TemplateProvisioner: Sendable {
  public struct Timing: Sendable {
    /// How long to wait for the guest agent after starting the VM.
    public var guestAgent: Duration
    public var pollInterval: Duration
    /// How long the whole recipe may take (downloads included).
    public var recipe: Duration
    /// How long the recipe itself waits for Docker or the k3s node.
    public var recipeReadinessSeconds: Int
    /// How long each stop signal gets to end the recipe's `tart exec` before escalating:
    /// SIGINT (Tart cleans up), then SIGTERM, then SIGKILL.
    public var recipeStop: Duration

    public init(
      guestAgent: Duration = .seconds(180),
      pollInterval: Duration = .seconds(2),
      recipe: Duration = .seconds(20 * 60),
      recipeReadinessSeconds: Int = TemplateScripts.defaultReadinessTimeoutSeconds,
      recipeStop: Duration = .seconds(2)
    ) {
      self.guestAgent = guestAgent
      self.pollInterval = pollInterval
      self.recipe = recipe
      self.recipeReadinessSeconds = recipeReadinessSeconds
      self.recipeStop = recipeStop
    }
  }

  public enum Phase: String, Sendable, Equatable {
    case cloning, starting, waitingForGuestAgent, provisioning, readingKubeconfig
  }

  public enum Event: Sendable, Equatable {
    case phase(Phase)
    /// Progress of the clone in 0...1.
    case progress(Double)
    /// One line of `tart clone` or recipe output.
    case line(String, isError: Bool)
  }

  public let client: TartClient
  /// Where `tart run` logs go, `<logDirectory>/<name>.log`. The app adopts VMs that log where it does.
  public let logDirectory: URL
  public let timing: Timing

  public init(client: TartClient, logDirectory: URL, timing: Timing = Timing()) {
    self.client = client
    self.logDirectory = logDirectory
    self.timing = timing
  }

  /// Clones the template's base image as `name` and provisions it. Cancelling the task cancels the
  /// running step; the VM, once cloned, is kept.
  public func create(
    _ template: LinuxTemplate, named name: String, authorizedKey: String,
    events: @escaping @Sendable (Event) -> Void = { _ in }
  ) async throws -> TemplateProvisioning {
    try await reportingCancellation {
      try await cloneBase(named: name, events: events)
      return try await provision(template, vm: name, authorizedKey: authorizedKey, events: events)
    }
  }

  /// Runs the recipe on an existing VM, starting it first when it isn't running. The recipe is
  /// idempotent, so this also continues a setup that failed or was interrupted.
  public func provision(
    _ template: LinuxTemplate, vm name: String, authorizedKey: String, includeKubeconfig: Bool = true,
    events: @escaping @Sendable (Event) -> Void = { _ in }
  ) async throws -> TemplateProvisioning {
    try await reportingCancellation {
      try Task.checkCancellation()
      let launch = try await startIfNeeded(name, events: events)
      events(.phase(.waitingForGuestAgent))
      try await waitForGuestAgent(name, launch: launch)
      try Task.checkCancellation()
      events(.phase(.provisioning))
      let user = try await runRecipe(template, on: name, authorizedKey: authorizedKey, events: events)
      guard template == .k3s, includeKubeconfig else { return TemplateProvisioning(user: user) }
      events(.phase(.readingKubeconfig))
      return TemplateProvisioning(user: user, kubeconfig: try await readKubeconfig(name))
    }
  }

  /// Cancelling interrupts whichever `tart` command is running, which then fails in its own way
  /// (a non-zero exit, `ProcessRunError.cancelled`…). Any of those is a cancellation, not a failure.
  private func reportingCancellation<Value>(_ body: () async throws -> Value) async throws -> Value {
    do {
      return try await body()
    } catch {
      if case TemplateProvisionError.localStopUnconfirmed = error { throw error }
      if Task.isCancelled { throw CancellationError() }
      throw error
    }
  }

  // MARK: - Steps

  /// Separate step for callers that bind retries to the identity of the newly cloned directory.
  public func cloneBase(named name: String, events: @escaping @Sendable (Event) -> Void) async throws {
    try Task.checkCancellation()
    events(.phase(.cloning))
    let operation = client.stream(.clone(CloneOptions(source: LinuxTemplate.baseImageReference, newName: name)))
    try await withTaskCancellationHandler {
      for await event in operation.events {
        switch event {
        case .progress(let fraction):
          events(.progress(fraction))
        case .line(let text, let isError):
          events(.line(text, isError: isError))
        case .finished(let exitCode, let message) where exitCode != 0:
          throw TartError(command: operation.command.commandLine, exitCode: exitCode, message: message ?? "")
        default:
          break
        }
      }
      // A cancelled clone can also outlive its consumer when it ignores SIGINT (finding 20):
      // don't return while the local process may still be running.
      if Task.isCancelled, await stopRecipe(operation) == .stillRunning {
        throw TemplateProvisionError.localStopUnconfirmed
      }
      try Task.checkCancellation()
    } onCancel: {
      operation.cancel()
    }
  }

  /// A `tart run` just launched, and where its output starts in the log.
  private struct Launch {
    let process: RunningVMProcess
    let logOffset: UInt64

    func checkStillRunning() throws {
      guard process.exitCode != nil else { return }
      throw TemplateProvisionError.startFailed(
        vm: process.vmName, logTail: TemplateProvisioner.logTail(process.logFile, from: logOffset, lines: 10))
    }
  }

  private func startIfNeeded(_ name: String, events: @Sendable (Event) -> Void) async throws -> Launch? {
    let vm = try await client.list(source: .local).first { $0.source == .local && $0.name == name }
    if vm?.state.isRunning == true { return nil }
    events(.phase(.starting))
    try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
    let logFile = logDirectory.appendingPathComponent("\(name).log")
    // Measured before launching: `tart run` can fail and write its error before `launch` returns.
    let logOffset = Self.size(of: logFile)
    let process = try client.launch(RunOptions(name: name, display: .headless, noClipboard: true), logFile: logFile)
    return Launch(process: process, logOffset: logOffset)
  }

  private func waitForGuestAgent(_ name: String, launch: Launch?) async throws {
    let deadline = ContinuousClock.now + timing.guestAgent
    while true {
      try launch?.checkStillRunning()
      if await guestAgentAnswers(name) { return }
      try launch?.checkStillRunning()
      guard ContinuousClock.now < deadline else {
        throw TemplateProvisionError.guestAgentTimeout(vm: name, seconds: Int(timing.guestAgent.components.seconds))
      }
      try await Task.sleep(for: timing.pollInterval)
    }
  }

  private func guestAgentAnswers(_ name: String) async -> Bool {
    (try? await client.execute(.exec(ExecOptions(name: name, command: ["true"])), timeout: .seconds(5))) != nil
  }

  private struct RecipeOutcome: Sendable {
    var exitCode: Int32 = -1
    var message: String?
    var user: String?
    var recentErrors: [String] = []
  }

  private func runRecipe(
    _ template: LinuxTemplate, on name: String, authorizedKey: String, events: @escaping @Sendable (Event) -> Void
  ) async throws -> String {
    let command = TemplateScripts.provision(
      template, authorizedKey: authorizedKey, readinessTimeoutSeconds: timing.recipeReadinessSeconds)
    let operation = client.stream(.exec(ExecOptions(name: name, command: command)))
    let limit = timing.recipe
    // nil when the deadline passed first; cancelling the consumer interrupts `tart exec`.
    let outcome: RecipeOutcome?
    do {
      outcome = try await withThrowingTaskGroup(of: RecipeOutcome?.self) { group in
        group.addTask { await Self.consume(operation, events: events) }
        group.addTask {
          try await Task.sleep(for: limit)
          return nil
        }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return first
      }
      try Task.checkCancellation()
    } catch {
      // A cancelled recipe mustn't be abandoned: a `tart exec` that ignores the SIGINT its
      // consumer sent would keep running (finding 20). End it, bounded, before returning.
      guard await stopRecipe(operation) != .stillRunning else { throw TemplateProvisionError.localStopUnconfirmed }
      throw error
    }
    guard let outcome else {
      // The deadline isn't reported until the local process is confirmed gone: SIGINT was
      // already sent by the consumer's handler; `stopRecipe` escalates when it's ignored.
      let localStop = await stopRecipe(operation)
      throw TemplateProvisionError.recipeTimedOut(
        vm: name, seconds: Int(limit.components.seconds), localStop: localStop)
    }
    guard outcome.exitCode == 0 else {
      let message = outcome.message.flatMap { $0.isEmpty ? nil : $0 } ?? outcome.recentErrors.joined(separator: "\n")
      throw TemplateProvisionError.recipeFailed(vm: name, exitCode: outcome.exitCode, message: message)
    }
    guard let user = outcome.user else { throw TemplateProvisionError.recipeIncomplete(vm: name) }
    return user
  }

  /// Ends the recipe's (or clone's) `tart` process and waits, bounded, until it's gone
  /// (SIGINT → SIGTERM → SIGKILL). Runs detached because the provisioning task may already be
  /// cancelled, and a cancelled task's `Task.sleep` returns without waiting (finding 20).
  @discardableResult
  private func stopRecipe(_ operation: TartOperation) async -> TartOperation.Stop {
    let grace = timing.recipeStop
    return await Task.detached(priority: .userInitiated) { await operation.stop(within: grace) }.value
  }

  private static func consume(_ operation: TartOperation, events: @Sendable (Event) -> Void) async -> RecipeOutcome {
    await withTaskCancellationHandler {
      var outcome = RecipeOutcome()
      for await event in operation.events {
        switch event {
        case .line(let text, let isError):
          events(.line(text, isError: isError))
          if isError {
            outcome.recentErrors = Array((outcome.recentErrors + [text]).suffix(10))
          } else if let user = TemplateScripts.readyUser(in: text) {
            outcome.user = user
          }
        case .finished(let exitCode, let message):
          outcome.exitCode = exitCode
          outcome.message = message
        default:
          break
        }
      }
      return outcome
    } onCancel: {
      operation.cancel()
    }
  }

  private func readKubeconfig(_ name: String) async throws -> String {
    let output: CommandOutput
    do {
      output = try await client.execute(
        .exec(ExecOptions(name: name, command: TemplateScripts.readKubeconfig())), timeout: .seconds(30))
    } catch let error as TartError {
      throw TemplateProvisionError.kubeconfigUnreadable(vm: name, detail: error.message)
    }
    guard output.stdoutString.contains("server:") else {
      throw TemplateProvisionError.kubeconfigUnreadable(vm: name, detail: "it names no cluster server.")
    }
    return output.stdoutString
  }

  // MARK: - Helpers

  private static func size(of file: URL) -> UInt64 {
    (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
  }

  /// The last `lines` lines written to `file` after `offset`.
  static func logTail(_ file: URL, from offset: UInt64, lines: Int) -> String {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: max(offset, size > 16_384 ? size - 16_384 : 0))
    let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    return text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
  }
}
