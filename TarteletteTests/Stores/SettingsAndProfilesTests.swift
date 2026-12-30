import Foundation
import Testing
import TarteletteKit

@testable import Tartelette

/// An in-memory `SecretStore`, so tests never touch the login Keychain.
nonisolated final class MemorySecretStore: SecretStore, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: String] = [:]

  init(_ values: [String: String] = [:]) { self.values = values }

  func read(service: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return values[service]
  }

  func write(_ value: String?, service: String) {
    lock.lock()
    defer { lock.unlock() }
    values[service] = (value?.isEmpty ?? true) ? nil : value
  }
}

@Suite("Settings and run profiles")
final class SettingsAndProfilesTests {
  /// Suites created by this test; removed when the test instance goes away so runs don't leave
  /// preference domains behind in the test host's container.
  private var suites: [String] = []

  isolated deinit {
    for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
  }

  private func defaults() -> UserDefaults {
    let suite = "tartelette-tests-\(UUID())"
    suites.append(suite)
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  // MARK: AppSettings

  @Test func defaultsMatchTheDocumentedValues() {
    let settings = AppSettings(defaults: defaults(), secrets: MemorySecretStore())
    #expect(settings.tartExecutablePath == nil)
    #expect(settings.tartHome == nil)
    #expect(settings.refreshInterval == 3)
    #expect(settings.metricsInterval == 1)
    #expect(settings.historyMinutes == 15)
    #expect(settings.showMenuBarExtra)
    #expect(!settings.stopVMsOnQuit)
    #expect(settings.defaultClipboardEngine == .automatic)
    #expect(settings.liveSyncByDefault)
    #expect(settings.maxAutoTransferMB == 50)
    #expect(settings.sshUsername == CatalogImage.defaultUsername)
    #expect(settings.effectiveSSHPassword == CatalogImage.defaultPassword)
    #expect(settings.tartVariables.isEmpty)
  }

  @Test func settingsPersistAcrossInstances() {
    let defaults = defaults()
    let secrets = MemorySecretStore()
    let first = AppSettings(defaults: defaults, secrets: secrets)
    first.refreshInterval = 7
    first.defaultClipboardEngine = .spice
    first.tartHome = "/tmp/tart-home"
    first.sshPassword = "s3cret"

    let second = AppSettings(defaults: defaults, secrets: secrets)
    #expect(second.refreshInterval == 7)
    #expect(second.defaultClipboardEngine == .spice)
    #expect(second.tartHome == "/tmp/tart-home")
    #expect(second.sshPassword == "s3cret")
    #expect(secrets.read(service: AppSettings.sshService) == "s3cret")

    first.tartHome = nil
    #expect(AppSettings(defaults: defaults, secrets: secrets).tartHome == nil)
  }

  @Test func tartVariablesNeedACompleteCredentialPair() {
    let settings = AppSettings(defaults: defaults(), secrets: MemorySecretStore())
    settings.disableAutoPrune = true
    #expect(settings.tartVariables == ["TART_NO_AUTO_PRUNE": "1"])

    settings.registryUsername = "octocat"
    #expect(settings.tartVariables["TART_REGISTRY_USERNAME"] == nil)  // no password yet

    settings.registryPassword = "token"
    settings.registryHostname = "ghcr.io"
    #expect(
      settings.tartVariables == [
        "TART_NO_AUTO_PRUNE": "1",
        "TART_REGISTRY_USERNAME": "octocat",
        "TART_REGISTRY_PASSWORD": "token",
        "TART_REGISTRY_HOSTNAME": "ghcr.io",
      ])
  }

  // MARK: Registry override draft

  @Test func registryDraftOnlyAcceptsConsistentSets() {
    #expect(RegistryOverrideDraft().isConsistent)  // clearing everything is fine
    #expect(RegistryOverrideDraft(username: "me", password: "", hostname: "").problem != nil)
    #expect(RegistryOverrideDraft(username: "", password: "pw", hostname: "").problem != nil)
    #expect(RegistryOverrideDraft(username: "", password: "", hostname: "ghcr.io").problem != nil)
    #expect(RegistryOverrideDraft(username: "me", password: "pw", hostname: "https://ghcr.io").problem != nil)
    #expect(RegistryOverrideDraft(username: "me", password: "pw", hostname: "ghcr.io").isConsistent)
    #expect(RegistryOverrideDraft(username: " me ", password: "pw", hostname: " localhost:5000 ").isConsistent)
  }

  @Test func registryDraftComparesNormalizedValues() {
    let draft = RegistryOverrideDraft(username: " me ", password: "pw", hostname: " ghcr.io ")
    #expect(draft.normalized == RegistryOverrideDraft(username: "me", password: "pw", hostname: "ghcr.io"))
    #expect(!draft.differs(username: "me", password: "pw", hostname: "ghcr.io"))
    #expect(draft.differs(username: "me", password: "other", hostname: "ghcr.io"))
  }

  // MARK: RunProfileStore

  @Test func profilesPersistRenameAndRemove() throws {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("tartelette-profiles-\(UUID())", isDirectory: true)
      .appendingPathComponent("profiles.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    let store = RunProfileStore(fileURL: file, defaultEngine: { .bridge })
    #expect(store.profile(for: "dev") == RunProfile(options: RunOptions(name: "dev"), clipboardEngine: .bridge))
    #expect(!store.hasCustomProfile("dev"))

    store.update("dev") { profile in
      profile.options.display = .headless
      profile.clipboardEngine = .off
      profile.stopTimeout = 5
    }
    let reloaded = RunProfileStore(fileURL: file, defaultEngine: { .bridge })
    #expect(reloaded.hasCustomProfile("dev"))
    #expect(reloaded.profile(for: "dev").options.display == .headless)
    #expect(reloaded.profile(for: "dev").clipboardEngine == .off)

    reloaded.rename(from: "dev", to: "prod")
    #expect(!reloaded.hasCustomProfile("dev"))
    #expect(reloaded.profile(for: "prod").options.name == "prod")
    #expect(reloaded.profile(for: "prod").stopTimeout == 5)
    #expect(RunProfileStore(fileURL: file, defaultEngine: { .bridge }).hasCustomProfile("prod"))

    reloaded.remove("prod")
    #expect(!RunProfileStore(fileURL: file, defaultEngine: { .bridge }).hasCustomProfile("prod"))
  }

  @Test func corruptProfileFileFallsBackToDefaults() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("tartelette-profiles-\(UUID()).json")
    try Data("not json".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let store = RunProfileStore(fileURL: file, defaultEngine: { .automatic })
    #expect(store.profiles.isEmpty)
    #expect(store.profile(for: "vm").options == RunOptions(name: "vm"))
  }

  // MARK: TartContext

  @MainActor @Test func replacedExecutableAtTheSamePathIsRequeried() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let executable = directory.appendingPathComponent("tart")
    let knownDump = #"{"command":{"subcommands":[{"commandName":"set","arguments":[]}]}}"#
    func install(version: String, dumpHelp: String) throws {
      let script = """
        #!/bin/sh
        case "$1" in
          --version) echo \(version) ;;
          --experimental-dump-help) printf '%s' '\(dumpHelp)' ;;
        esac
        """
      try script.write(to: executable, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
    func waitUntil(_ condition: () -> Bool) async throws {
      for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }

    // A first binary at the path: its version answers, but its help dump isn't valid JSON.
    try install(version: "2.43.0", dumpHelp: "{}")
    let settings = AppSettings(defaults: defaults(), secrets: MemorySecretStore())
    settings.tartExecutablePath = executable.path
    let context = TartContext()
    #expect(context.reload(settings: settings))
    try await waitUntil { context.version == "2.43.0" }
    #expect(!context.capabilities.isKnown)

    // The binary is replaced in place: same path and settings, so the environment is unchanged,
    // but what it answers is not. A cached answer would keep saying 2.43.0 / unknown.
    try install(version: "2.44.0", dumpHelp: knownDump)
    #expect(!context.reload(settings: settings))
    try await waitUntil { context.version == "2.44.0" }
    #expect(context.version == "2.44.0")
    #expect(context.capabilities.isKnown, "the capability cache was replaced, not reused")
    #expect(context.capabilities.supports("set"))
  }

  // MARK: KeyValueGrid

  @Test func keyValueRowsGetStableUniqueIdentities() {
    let rows = [KeyValueRow("State", "Running"), KeyValueRow("Disk", "a"), KeyValueRow("Disk", "b")]
    #expect(KeyValueGrid.identities(for: rows) == ["State", "Disk", "Disk#2"])
    #expect(KeyValueGrid.identities(for: rows) == KeyValueGrid.identities(for: rows))
  }
}
