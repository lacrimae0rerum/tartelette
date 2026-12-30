import Foundation
import TarteletteCore
import Testing

@testable import TarteletteGuest

/// Runs the template recipes on the host against fake guest tools (`sudo`, `apt-get`, `docker`,
/// `k3s`, `curl`…) that log their arguments. The real installs are checked on a real VM.
@Suite("Template recipes")
struct TemplateScriptsTests {
  static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey tartelette"

  @Test func theKeyTravelsAsAnArgumentNeverInsideTheScript() {
    let key = #"ssh-ed25519 AAAAC3Nz'$(touch /tmp/pwned)" tartelette"#
    for template in LinuxTemplate.allCases {
      let argv = TemplateScripts.provision(template, authorizedKey: key)
      #expect(argv.contains(key))
      #expect(!argv.contains { $0 != key && $0.contains("AAAAC3Nz") })
    }
  }

  @Test func scriptsParseUnderDash() throws {
    let commands = LinuxTemplate.allCases.map { TemplateScripts.provision($0, authorizedKey: Self.key) }
      + [TemplateScripts.readKubeconfig()]
    for argv in commands {
      let script = try innerScript(argv)
      let check = Process()
      check.executableURL = URL(fileURLWithPath: "/bin/dash")
      check.arguments = ["-n", "-c", script]
      try check.run()
      check.waitUntilExit()
      #expect(check.terminationStatus == 0)
    }
  }

  @Test func readyUserIsReadFromTheMarkerLine() {
    #expect(TemplateScripts.readyUser(in: "==> Starting Docker\nTARTELETTE_TEMPLATE_READY user=admin\n") == "admin")
    #expect(TemplateScripts.readyUser(in: "==> Starting Docker\n") == nil)
    #expect(TemplateScripts.readyUser(in: "TARTELETTE_TEMPLATE_READY user=\n") == nil)
  }

  // MARK: Docker

  @Test func dockerRecipeAuthorizesTheKeyOnceAndStartsDocker() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("docker", #"case "$1" in version) echo 28.5.1 ;; esac"#)
    try guest.seedAuthorizedKeys("ssh-rsa AAAAB3OtherKey someone@example\n")

    var output = CommandOutput(status: -1, stdout: Data(), stderr: Data())
    for _ in 0..<2 {
      output = try await guest.transport.run(TemplateScripts.provision(.docker, authorizedKey: Self.key, readinessTimeoutSeconds: 5))
      #expect(output.status == 0, "\(output.stderrString)")
      #expect(TemplateScripts.readyUser(in: output.stdoutString) == NSUserName())
    }

    #expect(try guest.authorizedKeys() == "ssh-rsa AAAAB3OtherKey someone@example\n\(Self.key)\n")
    #expect(try guest.permissions(".ssh") == 0o700)
    #expect(try guest.permissions(".ssh/authorized_keys") == 0o600)
    #expect(
      steps(output) == [
        "Authorizing Tartelette's SSH key", "Installing Docker Engine", "Starting Docker",
        "Verifying Docker Compose and Buildx",
      ])
    #expect(output.stdoutString.contains("Docker 28.5.1"))
    let calls = try guest.calls()
    #expect(calls.contains("sudo systemctl enable --now docker"))
    #expect(calls.contains("sudo usermod -aG docker \(NSUserName())"))
    // The engine, Compose and Buildx are all checked before the ready line (finding 19).
    #expect(calls.contains("docker compose version"))
    #expect(calls.contains("sudo docker compose version"))
    #expect(calls.contains("sudo docker buildx version"))
    #expect(!calls.contains { $0.contains("apt-get") })
  }

  @Test func dockerInstallFailureStopsTheRecipe() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("apt-get", #"echo "E: Could not get lock /var/lib/dpkg/lock-frontend" >&2; exit 100"#)

    let output = try await guest.transport.run(TemplateScripts.provision(.docker, authorizedKey: Self.key, readinessTimeoutSeconds: 5))

    #expect(output.status != 0)
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == nil)
    #expect(output.stderrString.contains("Could not get lock"))
    let calls = try guest.calls()
    let apt = try #require(calls.first { $0.contains("apt-get") })
    #expect(apt.contains("DEBIAN_FRONTEND=noninteractive"))
    #expect(apt.contains("DPkg::Lock::Timeout="))
    #expect(!calls.contains { $0.contains("systemctl") })
  }

  /// Finding 19, the inverted `auditRecipeMissingPlugins` expectation: an engine whose Compose
  /// and Buildx don't answer is not "already installed". The recipe installs again and fails
  /// instead of reporting success.
  @Test func dockerRecipeWithBrokenPluginsReinstallsAndFailsClosed() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool(
      "docker",
      #"case "$1" in version) echo 28.5.1 ;; compose|buildx) echo "docker: '$1' is not a docker command." >&2; exit 125 ;; esac"#)
    try guest.tool("apt-get", #"echo "E: Could not get lock /var/lib/dpkg/lock-frontend" >&2; exit 100"#)

    let output = try await guest.transport.run(
      TemplateScripts.provision(.docker, authorizedKey: Self.key, readinessTimeoutSeconds: 5))

    #expect(output.status != 0)
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == nil)
    #expect(output.stderrString.contains("Could not get lock"))
    // The engine alone no longer skips the install: the plugins were requested again.
    let calls = try guest.calls()
    #expect(calls.contains { $0.contains("apt-get") })
    #expect(!calls.contains { $0.contains("systemctl") })
  }

  /// The full install configures apt inside the guest, so its package list is checked directly
  /// here; TPL-03 verifies the install itself on a real Ubuntu VM.
  @Test func dockerInstallRequestsTheComposeAndBuildxPackages() {
    let installs = TemplateScripts.docker.split(separator: "\n").filter { $0.contains("aptget install") }
    #expect(installs.contains { $0.contains("docker-buildx-plugin") && $0.contains("docker-compose-plugin") })
  }

  // MARK: k3s

  @Test func k3sRecipeDownloadsTheInstallerAndWaitsForTheNode() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.pendingTool("k3s", FakeGuest.readyK3s)
    try guest.tool(
      "curl",
      #"""
      out=""
      while [ $# -gt 0 ]; do [ "$1" = -o ] && { out=$2; shift; }; shift; done
      printf '#!/bin/sh\necho "installer $*" >> "$FAKE_LOG"\ncp "$FAKE_BIN/k3s.pending" "$FAKE_BIN/k3s"\nchmod +x "$FAKE_BIN/k3s"\n' > "$out"
      """#)

    let output = try await guest.transport.run(TemplateScripts.provision(.k3s, authorizedKey: Self.key, readinessTimeoutSeconds: 5))

    #expect(output.status == 0, "\(output.stderrString)")
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == NSUserName())
    #expect(steps(output) == ["Authorizing Tartelette's SSH key", "Installing k3s", "Waiting for the k3s node"])
    #expect(output.stdoutString.contains("k3s version v1.34.1+k3s1"))
    let calls = try guest.calls()
    let download = try #require(calls.first { $0.hasPrefix("curl ") })
    #expect(download.hasPrefix("curl -sfL -o "))
    #expect(download.hasSuffix(" https://get.k3s.io"))
    #expect(calls.contains { $0.hasPrefix("installer") })
    // The downloaded installer doesn't stay behind.
    let installer = download.dropFirst("curl -sfL -o ".count).dropLast(" https://get.k3s.io".count)
    #expect(!FileManager.default.fileExists(atPath: String(installer)))
  }

  @Test func failedFlushDoesNotReportReady() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("k3s", FakeGuest.readyK3s)
    try guest.tool("sync", "exit 1")
    let output = try await guest.transport.run(TemplateScripts.provision(.k3s, authorizedKey: Self.key))
    #expect(output.status != 0)
    #expect(output.stderrString.contains("flush the guest disk"))
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == nil)
  }

  @Test func k3sInstallerDownloadFailureIsReported() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("curl", "exit 22")

    let output = try await guest.transport.run(TemplateScripts.provision(.k3s, authorizedKey: Self.key, readinessTimeoutSeconds: 5))

    #expect(output.status != 0)
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == nil)
    #expect(output.stderrString.contains("Couldn't download the k3s installer from get.k3s.io."))
  }

  @Test func k3sNodeThatNeverBecomesReadyTimesOut() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("k3s", #"case "$1" in kubectl) echo "probe   NotReady   control-plane,master   5s   v1.34.1+k3s1" ;; esac"#)

    let output = try await guest.transport.run(TemplateScripts.provision(.k3s, authorizedKey: Self.key, readinessTimeoutSeconds: 2))

    #expect(output.status != 0)
    #expect(TemplateScripts.readyUser(in: output.stdoutString) == nil)
    #expect(output.stderrString.contains("The k3s node didn't become ready within 2 seconds."))
  }

  // MARK: Key validation and kubeconfig

  @Test(arguments: ["not a key", "ssh-ed25519 AAAAok\nssh-rsa AAAAinjected"])
  func somethingThatIsNotOnePublicKeyIsRefused(_ key: String) async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()
    try guest.tool("docker", "exit 0")

    let output = try await guest.transport.run(TemplateScripts.provision(.docker, authorizedKey: key, readinessTimeoutSeconds: 5))

    #expect(output.status != 0)
    #expect(output.stderrString.contains("isn't a single SSH public key"))
    #expect(!FileManager.default.fileExists(atPath: guest.home.appendingPathComponent(".ssh/authorized_keys").path))
  }

  @Test func kubeconfigIsReadWithSudo() async throws {
    let guest = try FakeGuest()
    defer { guest.remove() }
    try guest.installBaseTools()

    _ = try await guest.transport.run(TemplateScripts.readKubeconfig())

    #expect(try guest.calls() == ["sudo cat /etc/rancher/k3s/k3s.yaml"])
  }

  // MARK: Helpers

  /// The recipe body inside `GuestScripts.userCommand`'s wrapper.
  private func innerScript(_ argv: [String]) throws -> String {
    let flag = try #require(argv.lastIndex(of: "-c"))
    return argv[argv.index(after: flag)]
  }

  private func steps(_ output: CommandOutput) -> [String] {
    output.stdoutString.split(separator: "\n").compactMap { line in
      line.hasPrefix(TemplateScripts.stepPrefix) ? String(line.dropFirst(TemplateScripts.stepPrefix.count)) : nil
    }
  }
}

/// A throwaway "guest" on the host: a HOME, and a bin directory of fake tools put first in PATH.
private struct FakeGuest {
  let root: URL
  var home: URL { root.appendingPathComponent("home") }
  var bin: URL { root.appendingPathComponent("bin") }
  var log: URL { root.appendingPathComponent("calls.log") }

  static let readyK3s = #"""
    case "$1" in
      kubectl) echo "probe   Ready   control-plane,master   5s   v1.34.1+k3s1" ;;
      --version) echo "k3s version v1.34.1+k3s1 (0123abcd)"; echo "go version go1.24" ;;
    esac
    """#

  init() throws {
    root = try TestFiles.temporaryDirectory("tartelette-template-tests")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: log.path, contents: nil)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  var transport: LocalTransport {
    LocalTransport(environment: [
      "HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin", "FAKE_LOG": log.path, "FAKE_BIN": bin.path,
    ])
  }

  /// A fake tool that logs `<name> <args>` and then runs `body`.
  func tool(_ name: String, _ body: String) throws {
    try write(name, body, to: bin.appendingPathComponent(name))
  }

  /// A fake tool the fake installer copies into place.
  func pendingTool(_ name: String, _ body: String) throws {
    try write(name, body, to: bin.appendingPathComponent("\(name).pending"))
  }

  /// `sudo` runs the command as is; `systemctl` and `usermod` only log.
  func installBaseTools() throws {
    let sudo = #"[ "$1" = -n ] && shift; printf '%s\n' "sudo $*" >> "$FAKE_LOG"; exec "$@""#
    try write(sudo, to: bin.appendingPathComponent("sudo"))
    try tool("sync", ":")
    try tool("systemctl", ":")
    try tool("usermod", ":")
  }

  func seedAuthorizedKeys(_ content: String) throws {
    let ssh = home.appendingPathComponent(".ssh")
    try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
    try Data(content.utf8).write(to: ssh.appendingPathComponent("authorized_keys"))
  }

  func authorizedKeys() throws -> String {
    try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
  }

  func permissions(_ relativePath: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(relativePath).path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
  }

  /// Logged calls, one per line. A `sudo` call is logged once, as `sudo <command>`, and the
  /// command it runs isn't logged again.
  func calls() throws -> [String] {
    let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    var result: [String] = []
    for line in lines {
      if let last = result.last, last.hasPrefix("sudo "), String(last.dropFirst(5)).hasPrefix(line) { continue }
      result.append(line)
    }
    return result
  }

  private func write(_ name: String, _ body: String, to url: URL) throws {
    try write("printf '%s\\n' \"\(name) $*\" >> \"$FAKE_LOG\"\n\(body)", to: url)
  }

  private func write(_ script: String, to url: URL) throws {
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
}
