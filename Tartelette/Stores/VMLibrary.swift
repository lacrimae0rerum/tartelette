import AppKit
import Foundation
import Observation
import TarteletteInstall
import TarteletteKit

/// A VM appeared, disappeared or changed state between two refreshes.
nonisolated struct VMStateChange: Equatable {
  let name: String
  /// nil when the VM is new.
  let oldState: VMState?
  /// nil when the VM was deleted or renamed away.
  let newState: VMState?
}

/// The local VMs and cached images, their configuration, and every VM action.
///
/// State comes from polling `tart list --format json` and reading each VM's `config.json`
/// (never `tart get`, which bumps access dates and skews `tart prune`). Sheets run Tart commands
/// through `perform(_:)` (await the result, then dismiss) or `performInBackground(_:)`
/// (long operations: dismiss immediately, progress shows in Activity).
@Observable
final class VMLibrary {
  private(set) var vms: [VMListing] = []
  private(set) var images: [VMListing] = []
  private(set) var configs: [String: VMConfigFile] = [:]
  private struct Launch {
    let process: RunningVMProcess
    let options: RunOptions
    let engine: ClipboardEngine
  }

  /// VM names can be reused across Tart homes. Keep one-shot options bound to their process.
  private var launches: [URL: [String: Launch]] = [:]
  private var currentLaunches: [String: Launch] { launches[context.paths.home] ?? [:] }
  var launched: [String: RunningVMProcess] { currentLaunches.mapValues(\.process) }
  var launchedOptions: [String: RunOptions] { currentLaunches.mapValues(\.options) }

  /// Running VMs that Tartelette started in an earlier session (matched through the run log).
  private(set) var adoptedLaunches: Set<String> = []
  /// VNC URLs printed by `tart run --vnc*`.
  private(set) var vncURLs: [String: URL] = [:]
  /// Last resolved IP address per VM.
  private(set) var ipAddresses: [String: String] = [:]
  private(set) var isRefreshing = false
  private(set) var hasLoaded = false
  private(set) var lastError: String?
  private(set) var lastRefresh: Date?
  /// Number of listing attempts applied so far (successful or not); see `refreshAndWait()`.
  private(set) var listGeneration = 0
  /// The client whose listing attempt completed last, successfully or not; nil while Tart is
  /// gone. Listings of a client that was replaced mid-refresh are discarded and never recorded
  /// here, so `refreshAndWait()` can tell the current environment's answer from a stale one.
  private(set) var listedClient: TartClient?

  /// Observers notified after each refresh that changed something (ClipboardCenter, MetricsCenter,
  /// Dock badge).
  var onChange: [([VMStateChange]) -> Void] = []

  private let context: TartContext
  private let settings: AppSettings
  private let profiles: RunProfileStore
  private let agents: AgentAccessStore
  private let jobs: JobCenter
  private let navigation: NavigationModel
  private var pollTask: Task<Void, Never>?
  private var refreshPending = false
  private var watcher: DirectoryWatcher?

  init(
    context: TartContext, settings: AppSettings, profiles: RunProfileStore, agents: AgentAccessStore, jobs: JobCenter,
    navigation: NavigationModel
  ) {
    self.context = context
    self.settings = settings
    self.profiles = profiles
    self.agents = agents
    self.jobs = jobs
    self.navigation = navigation
  }

  // MARK: Queries

  var runningVMs: [VMListing] { vms.filter(\.state.isRunning) }
  var runningCount: Int { runningVMs.count }

  func vm(named name: String) -> VMListing? { vms.first { $0.name == name } }
  func config(of name: String) -> VMConfigFile? { configs[name] }
  func os(of name: String) -> VMOperatingSystem { configs[name]?.operatingSystem ?? .unknown }
  func state(of name: String) -> VMState { vm(named: name)?.state ?? .stopped }
  func isRunning(_ name: String) -> Bool { state(of: name).isRunning }

  /// The PID holding the VM lock (the `tart run` process), wherever it was started.
  func pid(of name: String) -> Int32? { VMLock.holderPID(vmNamed: name, paths: context.paths) }

  /// `~/Library/Logs/Tartelette/<name>.log`, where `tart run` output goes.
  func logFile(for name: String) -> URL {
    agents.paths.logs.appendingPathComponent("\(name).log")
  }

  /// Whether `tart suspend` is safe: Tart kills VMs that weren't started with `--suspendable`,
  /// so only a process this app started with the option in this session qualifies. A saved
  /// profile — or a change to it — says nothing about how the running process was started, and
  /// neither does adopting a VM from an earlier session: without evidence the action stays
  /// disabled, and enabling “Suspendable” applies to the next launch.
  func canSuspend(_ name: String) -> Bool {
    guard isRunning(name), suspendProblems(of: name).isEmpty else { return false }
    guard let launch = currentLaunches[name], launch.process.isRunning else { return false }
    return launch.options.suspendable && pid(of: name) == launch.process.pid
  }

  /// The clipboard engine in effect for a VM: the one its current `tart run` process was
  /// started with. An adopted launch without a verifiable choice cannot opt into the bridge.
  func effectiveEngine(for name: String) -> ClipboardEngine {
    if let launch = currentLaunches[name], launch.process.isRunning { return launch.engine }
    if isRunning(name) {
      if let pid = pid(of: name), let engine = settings.recordedClipboardEngine(for: pid) { return engine }
      if adoptedLaunches.contains(name) { return .off }
    }
    return profiles.profile(for: name).clipboardEngine.resolved(for: os(of: name))
  }

  /// The problems that stop Tart from suspending (or resuming) this VM; empty when it can.
  ///
  /// The same facts feed the Run Options validation, so the editor and this final check agree.
  func suspendProblems(of name: String) -> [String] {
    SuspendSupport.suspendProblems(os: os(of: name), config: config(of: name), requirements: suspendRequirements)
  }

  /// What suspending a Linux VM needs from the Tart in use: a provable release of 2.42 or later.
  ///
  /// `tart --version` wins; a managed copy's folder names the version before it answers. A
  /// `SNAPSHOT` build has no release number, so it doesn't count.
  private var suspendRequirements: SuspendSupport.Requirements {
    var version = context.version.flatMap(TartVersion.init)
    if context.version == nil, case .managed(let folderVersion)? = context.environment?.source {
      version = folderVersion.flatMap(TartVersion.init)
    }
    let caps = context.capabilities
    let supported = caps.isKnown && caps.supports("run", option: "suspendable") && caps.supports("suspend")
    return SuspendSupport.Requirements(
      linuxSuspendSupported: supported && (version.map { $0 >= TartVersion(major: 2, minor: 42) } ?? false))
  }

  // MARK: Refreshing

  func startPolling() {
    pollTask?.cancel()
    installWatcher()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.refresh()
        let base = max(1, self.settings.refreshInterval)
        let interval = NSApp.isActive ? base : base * 3
        try? await Task.sleep(for: .seconds(interval))
      }
    }
  }

  func stopPolling() {
    pollTask?.cancel()
    pollTask = nil
    watcher = nil
  }

  /// Requests a refresh soon; coalesces with one already in flight.
  func refreshSoon(after delay: Duration = .zero) {
    Task {
      if delay > .zero { try? await Task.sleep(for: delay) }
      await refresh()
    }
  }

  private func resetIfInventoryChanged() {
    if listedClient?.environment.paths.home != context.client?.environment.paths.home {
      applyListing([], configs: [:])
      ipAddresses.removeAll()
      vncURLs.removeAll()
      adoptedLaunches.removeAll()
    }
  }

  func refresh() async {
    resetIfInventoryChanged()
    guard !isRefreshing else {
      refreshPending = true
      return
    }
    isRefreshing = true
    defer { isRefreshing = false }
    while true {
      refreshPending = false
      // Read the client per attempt: TART_HOME may have changed while a listing was in flight.
      guard let client = context.client else {
        lastError = nil
        applyListing([], configs: [:])
        hasLoaded = true
        listGeneration += 1
        listedClient = nil
        return
      }
      do {
        let listing = try await client.list()
        guard context.client === client else {
          resetIfInventoryChanged()
          continue
        }
        var newConfigs: [String: VMConfigFile] = [:]
        for vm in listing where vm.source == .local {
          newConfigs[vm.name] = (try? client.configuration(of: vm.name)) ?? configs[vm.name]
        }
        applyListing(listing, configs: newConfigs)
        lastError = nil
      } catch {
        // The failure of a replaced client says nothing about the current environment either.
        guard context.client === client else {
          resetIfInventoryChanged()
          continue
        }
        lastError = error.localizedDescription
      }
      hasLoaded = true
      lastRefresh = .now
      listGeneration += 1
      listedClient = client
      if !refreshPending { return }
    }
  }

  /// Refreshes and returns only after a listing that started after this call has been applied —
  /// and only when that listing belongs to the client that is current when the wait ends: a
  /// listing from a replaced client (TART_HOME changed mid-refresh) describes another inventory
  /// and is discarded by `refresh()`, so the wait goes on until the active environment answered.
  ///
  /// `refresh()` returns at once when another refresh is in flight; callers that must act on the
  /// current environment (for example after TART_HOME changed) need a listing that started later.
  func refreshAndWait() async {
    while !Task.isCancelled {
      // A refresh in flight may already be past its listing call: wait for one more after it.
      let target = listGeneration + (isRefreshing ? 2 : 1)
      while listGeneration < target, !Task.isCancelled {
        if isRefreshing {
          try? await Task.sleep(for: .milliseconds(50))
        } else {
          await refresh()
        }
      }
      // The attempt that reached the target belonged to the client that was current when it
      // completed. When the environment changed while we waited, one more round lists it;
      // every round completes a real attempt, so the wait never spins.
      if listedClient === context.client { return }
    }
  }

  private func applyListing(_ listing: [VMListing], configs newConfigs: [String: VMConfigFile]) {
    let newVMs = listing.filter { $0.source == .local }
    let changes = Self.stateChanges(from: vms, to: newVMs)

    if vms != newVMs { vms = newVMs }
    let newImages = listing.filter { $0.source == .oci }
    if images != newImages { images = newImages }
    if configs != newConfigs { configs = newConfigs }
    for change in changes where change.newState?.isRunning != true {
      vncURLs[change.name] = nil
      adoptedLaunches.remove(change.name)
    }
    for change in changes where change.newState?.isRunning == true && launched[change.name] == nil {
      if let pid = pid(of: change.name), Self.logRecordsLaunch(of: pid, in: logFile(for: change.name)) {
        adoptedLaunches.insert(change.name)
      }
    }
    if !changes.isEmpty {
      for observer in onChange { observer(changes) }
    }
  }

  private func installWatcher() {
    let directory = context.paths.vms
    watcher = DirectoryWatcher(url: directory) { [weak self] in
      self?.refreshSoon(after: .milliseconds(300))
    }
  }

  // MARK: Running

  /// Starts a VM with its saved run profile; `adjust` tweaks the options for this launch only
  /// (e.g. headless, VNC or recovery from the Start menu).
  func start(_ name: String, adjusting adjust: ((inout RunOptions) -> Void)? = nil) {
    var options = profiles.profile(for: name).options
    adjust?(&options)
    start(name, options: options)
  }

  /// Starts a VM with explicit options (the Run Options sheet). Applies the clipboard engine:
  /// `clipboardEngine` overrides the saved profile's engine for this launch only.
  func start(_ name: String, options requested: RunOptions, clipboardEngine: ClipboardEngine? = nil) {
    guard let client = context.client else { return }
    if isRunning(name) {
      showWindow(name)
      return
    }
    let os = os(of: name)
    if os == .macOS {
      let runningMacs = runningVMs.filter { $0.name != name && self.os(of: $0.name) == .macOS }.count
      if runningMacs >= VirtualizationLimits.maximumConcurrentMacOSGuests {
        navigation.show(
          title: "Can't start “\(name)”",
          message: "macOS allows at most two macOS virtual machines to run at the same time. Stop one of them first.")
        return
      }
    }

    var options = requested
    options.name = name
    // Final check before launching, for the saved profile and the Run Options sheet alike:
    // a suspendable start must be able to suspend, and Tart resumes a suspended VM as if it had
    // `--suspendable` on, so its checks apply to resumes too.
    let state = state(of: name)
    if options.suspendable || state == .suspended {
      let problems = SuspendSupport.resumeProblems(
        os: os, config: config(of: name), options: options, requirements: suspendRequirements)
      guard problems.isEmpty else {
        let hint =
          state == .suspended
          ? "\n\nDiscarding the saved state (Stop with Options) lets the VM start from scratch."
          : ""
        navigation.show(title: "Can't start “\(name)”", message: problems.joined(separator: "\n") + hint)
        return
      }
    }
    if state == .suspended { options.suspendable = true }
    // Values tart's argument syntax can't carry are left out of argv; never launch without them.
    guard options.isLaunchable else {
      navigation.show(
        title: "Can't start “\(name)”",
        message: options.validationProblems.joined(separator: "\n") + "\n\nFix them in Run Options.")
      return
    }
    let caps = context.capabilities
    if case .localSocket = options.network, !caps.isKnown || !caps.supports("run", option: "net-fd") {
      navigation.show(title: "Can't start “\(name)”", message: "Verify Tart supports --net-fd or select another network.")
      return
    }
    if !options.vsockPorts.isEmpty, !caps.isKnown || !caps.supports("run", option: "vsock-socket") {
      navigation.show(title: "Can't start “\(name)”", message: "Verify Tart supports --vsock-socket or remove the ports.")
      return
    }
    let engine = (clipboardEngine ?? profiles.profile(for: name).clipboardEngine).resolved(for: os)
    if engine == .bridge || engine == .off { options.noClipboard = true }

    let logFile = logFile(for: name)
    let logOffset = (try? FileManager.default.attributesOfItem(atPath: logFile.path)[.size] as? UInt64) ?? 0
    do {
      let process = try client.launch(options, logFile: logFile)
      settings.recordClipboardEngine(engine, for: process.pid)
      launches[client.environment.paths.home, default: [:]][name] = Launch(process: process, options: options, engine: engine)
      vncURLs[name] = nil
      watch(process, options: options, logOffset: logOffset)
      refreshSoon(after: .milliseconds(700))
    } catch {
      navigation.show(error: error, title: "Couldn't start “\(name)”")
    }
  }

  private func watch(_ process: RunningVMProcess, options: RunOptions, logOffset: UInt64) {
    let name = process.vmName
    let home = context.paths.home
    if options.display == .vnc || options.display == .vncExperimental {
      Task { [weak self] in
        for _ in 0..<90 {
          try? await Task.sleep(for: .seconds(1))
          guard let self, self.launched[name] === process, process.isRunning else { return }
          if let url = Self.vncURL(in: process.logFile, from: logOffset) {
            self.vncURLs[name] = url
            return
          }
        }
      }
    }
    Task { [weak self] in
      let code = await process.waitForExit()
      guard let self else { return }
      guard self.launches[home]?[name]?.process === process else { return }
      self.launches[home]?[name] = nil
      if self.launches[home]?.isEmpty == true { self.launches[home] = nil }
      guard self.context.paths.home == home else { return }
      await self.refresh()
      let normal: Set<Int32> = [0, 128 + SIGINT, 128 + SIGTERM, 128 + SIGKILL]
      if !normal.contains(code) {
        let tail = Self.logTail(process.logFile, from: logOffset, lines: 10)
        self.navigation.show(
          title: "“\(name)” stopped unexpectedly",
          message: tail.isEmpty ? "Tart exited with code \(code)." : "Tart exited with code \(code):\n\n\(tail)")
      }
    }
  }

  /// Asks the guest OS to shut down cleanly.
  ///
  /// A macOS guest is asked from the inside through the Tart Guest Agent (never SSH), since a
  /// headless one ignores SIGUSR2; it gets SIGUSR2 only when the agent doesn't take the request.
  /// Other guests get SIGUSR2 to `tart run` (the guest may show a dialog). See `GuestShutdown`.
  func requestShutdown(_ name: String) {
    guard let target = shutdownTarget(name) else { return }
    Task { [weak self] in
      do {
        _ = try await GuestShutdown.request(for: target.os, through: target.transport, stopRequest: target.stopRequest)
        self?.refreshSoon(after: .seconds(2))
      } catch {
        self?.navigation.show(error: error, title: "Couldn't shut down “\(name)”")
      }
    }
  }

  /// How `name`'s guest is asked to shut down: through the Tart Guest Agent (never SSH), or with
  /// SIGUSR2 to `tart run`. Nil until `tart` is found.
  func shutdownTarget(_ name: String) -> GuestShutdown.Target? {
    guard let client = context.client, let environment = context.environment else { return nil }
    let transport = TartExecTransport(
      vmName: name, tartExecutable: environment.executable, environment: environment.variables(forRun: false),
      runner: context.runner)
    return GuestShutdown.Target(name: name, os: os(of: name), transport: transport) {
      try client.send(.requestGuestShutdown, toVM: name)
    }
  }

  /// The VMs to ask to shut down on quit: those this app started that are still running, by name.
  nonisolated static func vmsToShutDownOnQuit(launched: some Sequence<String>, vms: [VMListing]) -> [String] {
    let running = Set(vms.filter(\.state.isRunning).map(\.name))
    return launched.filter(running.contains).sorted()
  }

  /// `tart stop`: powers the VM off after the profile's timeout. On a suspended VM this discards
  /// the snapshot (callers should confirm first).
  func stop(_ name: String, timeout: Int? = nil) {
    let seconds = timeout ?? profiles.profile(for: name).stopTimeout
    jobs.run(.stop(name: name, timeoutSeconds: seconds)) { [weak self] job in
      self?.refreshSoon()
      // A VM that already stopped on its own is what the user wanted; don't report it.
      if case .failed(let message) = job.state, !message.contains("is not running") {
        self?.navigation.show(title: "Couldn't stop “\(name)”", message: message)
      }
    }
  }

  /// Kills the `tart run` process immediately (SIGKILL). Unsaved guest data is lost.
  func forceStop(_ name: String) {
    guard let pid = pid(of: name) else { return }
    if kill(pid, SIGKILL) != 0 {
      navigation.show(title: "Couldn't force “\(name)” to stop", message: String(cString: strerror(errno)))
    }
    refreshSoon(after: .milliseconds(500))
  }

  /// `tart suspend` (VMs started with `--suspendable`; Linux VMs also need Tart 2.42 and a
  /// machine identifier).
  func suspend(_ name: String) {
    let problems = suspendProblems(of: name)
    guard canSuspend(name) else {
      navigation.show(
        title: "“\(name)” can't be suspended",
        message: problems.isEmpty
          ? "Only VMs started with “Suspendable” enabled can be suspended; Tart would otherwise stop the VM. Turn it on in Run Options and restart the VM."
          : problems.joined(separator: "\n"))
      return
    }
    jobs.run(.suspend(name: name)) { [weak self] job in
      self?.refreshSoon(after: .seconds(1))
      if case .failed(let message) = job.state {
        self?.navigation.show(title: "Couldn't suspend “\(name)”", message: message)
      }
    }
  }

  /// Brings Tart's VM window to the front, or opens Screen Sharing for VNC sessions.
  func showWindow(_ name: String) {
    if let pid = pid(of: name), let app = NSRunningApplication(processIdentifier: pid), app.activate() {
      return
    }
    if let url = vncURLs[name] {
      NSWorkspace.shared.open(url)
      return
    }
    navigation.show(
      title: "“\(name)” has no window",
      message: "The VM is running without a display. Use Terminal, SSH or Screen Sharing to reach it.")
  }

  // MARK: Access

  /// Opens an interactive shell in Terminal (`tart exec -i -t <vm> <shell>`; needs the guest agent).
  func openTerminal(_ name: String) {
    let shell = os(of: name) == .linux ? "bash -l" : "zsh -l"
    let commandLine = "\(context.quotedExecutable) exec -i -t \(ShellQuoting.quote(name)) \(shell)"
    do {
      try TerminalLauncher.open(
        commandLine: commandLine, title: name,
        tartDirectory: Self.terminalTartDirectory(for: context.environment),
        tartHome: Self.terminalTartHome(for: context.environment))
    } catch {
      navigation.show(error: error, title: "Couldn't open Terminal")
    }
  }

  /// The directory Terminal puts first on `PATH`, so `tart` there is the Tart the app uses: a copy
  /// Tartelette manages isn't on the user's `PATH`.
  nonisolated static func terminalTartDirectory(for environment: TartEnvironment?) -> URL? {
    environment?.executable.deletingLastPathComponent()
  }

  /// The Tart inventory (`TART_HOME`) the app uses, exported explicitly in Terminal scripts: a
  /// `TART_HOME` set by the user's shell must not point `tart` at another inventory — and at a
  /// homonymous VM there.
  nonisolated static func terminalTartHome(for environment: TartEnvironment?) -> URL? {
    environment?.paths.home
  }

  /// Resolves the VM's IP and opens `ssh <user>@<ip>` in Terminal.
  func openSSH(_ name: String) async {
    do {
      let address = try await resolveIP(name)
      // Local VMs reuse DHCP addresses, so a pinned host key would routinely be "wrong".
      let commandLine =
        "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        + ShellQuoting.quote("\(settings.sshUsername)@\(address)")
      try TerminalLauncher.open(
        commandLine: commandLine, title: "\(name) — SSH",
        tartDirectory: Self.terminalTartDirectory(for: context.environment))
    } catch {
      navigation.show(error: error, title: "Couldn't connect to “\(name)”")
    }
  }

  /// `tart ip` with the profile's resolver.
  @discardableResult
  func resolveIP(_ name: String, resolver: IPOptions.Resolver? = nil, waitSeconds: Int = 5) async throws -> String {
    guard let client = context.client else { throw JobError.failed("Tart isn't available.") }
    let chosen = resolver ?? profiles.profile(for: name).ipResolver
    let address = try await client.ipAddress(IPOptions(name: name, waitSeconds: waitSeconds, resolver: chosen))
    ipAddresses[name] = address
    return address
  }

  func copyIP(_ name: String) async {
    do {
      let address = try await resolveIP(name)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(address, forType: .string)
    } catch {
      navigation.show(error: error, title: "Couldn't get the IP address of “\(name)”")
    }
  }

  func revealInFinder(_ name: String) {
    NSWorkspace.shared.activateFileViewerSelecting([context.paths.vmDirectory(name)])
  }

  func revealLog(_ name: String) {
    let file = logFile(for: name)
    if FileManager.default.fileExists(atPath: file.path) {
      NSWorkspace.shared.activateFileViewerSelecting([file])
    } else {
      NSWorkspace.shared.open(file.deletingLastPathComponent())
    }
  }

  // MARK: Mutations (used by sheets)

  /// Runs a command as a job, waits for it and refreshes. Throws with Tart's message on failure.
  func perform(_ command: TartCommand, standardInput: Data? = nil, title: String? = nil) async throws {
    defer { refreshSoon() }
    try await jobs.runAndWait(command, standardInput: standardInput, title: title)
  }

  /// Starts a long-running command (pull, clone, create, push, import, export) and returns at once.
  /// `onSuccess` runs on the main actor after it finished successfully; failures raise an alert.
  @discardableResult
  func performInBackground(_ command: TartCommand, title: String? = nil, onSuccess: (() -> Void)? = nil) -> Job {
    jobs.run(command, title: title) { [weak self] job in
      self?.refreshSoon()
      switch job.state {
      case .succeeded: onSuccess?()
      case .failed(let message): self?.navigation.show(title: "\(job.title) failed", message: message)
      case .cancelled, .running: break
      }
    }
  }

  /// `tart rename`; keeps the run profile, agent access level and selection.
  func rename(_ name: String, to newName: String) async throws {
    try await perform(.rename(name: name, newName: newName))
    profiles.rename(from: name, to: newName)
    agents.renameVM(from: name, to: newName)
    if navigation.selection == .vm(name) { navigation.selection = .vm(newName) }
  }

  /// `tart delete`; refuses running VMs up front with a clear message.
  func delete(_ names: [String]) async throws {
    let running = names.filter(isRunning)
    guard running.isEmpty else {
      throw JobError.failed("Stop \(running.map { "“\($0)”" }.joined(separator: ", ")) before deleting.")
    }
    try await perform(.delete(names: names))
    agents.removeVMs(names)
    for name in names {
      profiles.remove(name)
      if navigation.selection == .vm(name) { navigation.selection = .dashboard }
    }
  }

  /// `tart set`; refreshes the cached configuration and verifies the change landed in
  /// `config.json` (the MAC address and the display, with or without a `@ppi` density).
  func applySettings(_ options: SetOptions) async throws {
    let client = context.client
    try await perform(.set(options))
    guard client === context.client else { throw JobError.failed("Tart changed while saving. Check the original VM.") }
    let readBack = try? client?.configuration(of: options.name)
    if let readBack { configs[options.name] = readBack }
    guard let readBack else {
      throw JobError.failed("Tartelette couldn't re-read the VM's configuration after saving it.")
    }
    let mismatches = SetVerification.problems(applied: options, readBack: readBack)
    guard mismatches.isEmpty else {
      throw JobError.failed(mismatches.joined(separator: " "))
    }
  }

  /// Whether a running VM was started by Tartelette — in this session or an earlier one.
  func wasStartedByTartelette(_ name: String) -> Bool {
    launched[name] != nil || adoptedLaunches.contains(name)
  }

  /// State transitions between two listings of local VMs: appeared (old state nil), changed, and
  /// disappeared (new state nil), sorted by name. Unchanged VMs produce nothing.
  nonisolated static func stateChanges(from old: [VMListing], to new: [VMListing]) -> [VMStateChange] {
    let oldStates = Dictionary(old.map { ($0.name, $0.state) }, uniquingKeysWith: { first, _ in first })
    let newStates = Dictionary(new.map { ($0.name, $0.state) }, uniquingKeysWith: { first, _ in first })
    var changes: [VMStateChange] = []
    for (name, state) in newStates where oldStates[name] != state {
      changes.append(VMStateChange(name: name, oldState: oldStates[name], newState: state))
    }
    for (name, state) in oldStates where newStates[name] == nil {
      changes.append(VMStateChange(name: name, oldState: state, newState: nil))
    }
    return changes.sorted { $0.name < $1.name }
  }

  // MARK: Log helpers

  /// True when the run log's latest launch header was written when process `pid` started, i.e. the
  /// VM was launched by Tartelette (possibly before the app was last quit).
  nonisolated static func logRecordsLaunch(of pid: Int32, in file: URL) -> Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
    let started = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    let header = logTail(file, lines: 400)
      .split(whereSeparator: \.isNewline)
      .last { $0.hasPrefix("=== ") }
    guard let header, let end = header.range(of: " — ") else { return false }
    let stamp = header[header.index(header.startIndex, offsetBy: 4)..<end.lowerBound]
    guard let written = ISO8601DateFormatter().date(from: String(stamp)) else { return false }
    return abs(written.timeIntervalSince(started)) < 15
  }

  nonisolated static func logTail(_ file: URL, from offset: UInt64 = 0, lines: Int) -> String {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    let start = max(offset, size > 16_384 ? size - 16_384 : 0)
    try? handle.seek(toOffset: start)
    let data = (try? handle.readToEnd()) ?? Data()
    let text = String(decoding: data, as: UTF8.self)
    return text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
  }

  nonisolated static func vncURL(in file: URL, from offset: UInt64) -> URL? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    try? handle.seek(toOffset: offset)
    let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    return text.split(whereSeparator: \.isNewline).lazy.compactMap { TartOutputParsing.parseVNCURL(String($0)) }.first
  }
}

/// Calls `handler` on the main actor whenever entries are added, removed or renamed in a directory.
final class DirectoryWatcher {
  private let source: (any DispatchSourceFileSystemObject)?

  init?(url: URL, handler: @escaping @MainActor () -> Void) {
    let descriptor = open(url.path, O_EVTONLY)
    guard descriptor >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
    source.setEventHandler {
      MainActor.assumeIsolated { handler() }
    }
    source.setCancelHandler { close(descriptor) }
    source.resume()
    self.source = source
  }

  deinit {
    source?.cancel()
  }
}
