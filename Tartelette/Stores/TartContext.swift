import Foundation
import Observation
import TarteletteKit

/// The detected Tart installation shared by every store.
///
/// `client` is nil until `tart` is found; screens then show onboarding.
@Observable
final class TartContext {
  private(set) var environment: TartEnvironment?
  private(set) var client: TartClient?
  private(set) var version: String?
  private(set) var capabilities: TartCapabilities = .unknown
  let runner = ProcessRunner()

  var isAvailable: Bool { client != nil }
  var paths: TartPaths { environment?.paths ?? .resolve() }

  /// Re-detects `tart` with the current settings. Returns true when the environment changed.
  ///
  /// The executable at the resolved path can be replaced in place without the environment
  /// changing (e.g. Homebrew upgrading it), so the version and capabilities are re-read on every
  /// call: a cached answer would keep describing a binary that is no longer there.
  @discardableResult
  func reload(settings: AppSettings) -> Bool {
    var detected = TartEnvironment.detect(
      preferredExecutablePath: settings.tartExecutablePath,
      tartHome: settings.tartHome
    )
    detected?.extraVariables = settings.tartVariables
    let changed = detected != environment
    environment = detected
    client = detected.map { TartClient(environment: $0, runner: runner) }
    version = nil
    capabilities = .unknown
    if let client {
      Task { await readInstallation(using: client) }
    }
    return changed
  }

  /// A fresh client bypasses the cached help dump after an in-place upgrade.
  func refreshInstallation() async {
    guard let environment else { return }
    let fresh = TartClient(environment: environment, runner: runner)
    client = fresh
    await readInstallation(using: fresh)
  }

  private func readInstallation(using client: TartClient) async {
    let version = try? await client.version()
    let capabilities = await client.capabilities()
    guard self.client === client else { return }
    self.version = version
    self.capabilities = capabilities
  }

  /// The `tart` path quoted for shell command lines (Terminal launches).
  var quotedExecutable: String {
    ShellQuoting.quote(environment?.executable.path ?? "tart")
  }
}
