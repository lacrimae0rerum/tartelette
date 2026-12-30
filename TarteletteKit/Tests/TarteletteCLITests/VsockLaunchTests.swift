import Foundation
import Testing
import TarteletteCore

@testable import TarteletteCLI

/// `--vsock-socket` through `TartClient.launch`: the socket paths are checked before the
/// process exists and never created or removed by the app.
@Suite("Vsock socket launch")
struct VsockLaunchTests {
  /// A fake-tart environment whose TART_HOME is short enough for `sockaddr_un.sun_path`.
  private func client(over fake: FakeTart) -> TartClient {
    let home = URL(fileURLWithPath: "/tmp/tvsock-\(UUID().uuidString)", isDirectory: true)
    let environment = TartEnvironment(
      executable: fake.executable, paths: TartPaths(home: home),
      extraVariables: ["FAKE_TART_DIR": fake.directory.path])
    return TartClient(environment: environment)
  }

  @Test func launchRefusesAnOccupiedSocketPathAndNeverRemovesIt() throws {
    let fake = try FakeTart(customHome: true)
    defer { fake.remove() }
    let client = self.client(over: fake)
    defer { try? FileManager.default.removeItem(at: client.environment.paths.home) }
    let vmDirectory = client.environment.paths.vmDirectory("dev")
    try FileManager.default.createDirectory(at: vmDirectory, withIntermediateDirectories: true)
    let socket = vmDirectory.appendingPathComponent("vsock-4000.sock")
    try Data("third-party".utf8).write(to: socket)

    #expect(throws: VsockSockets.PreflightError.pathOccupied(socket.path)) {
      try client.launch(
        RunOptions(name: "dev", vsockSocketPorts: [4000]),
        logFile: fake.directory.appendingPathComponent("run.log"))
    }
    // The app never unlinks: the file is left exactly as it was, and no process was spawned.
    #expect(try String(contentsOf: socket, encoding: .utf8) == "third-party")
    #expect(fake.recorded("args-run.txt").isEmpty)
  }

  @Test func launchForwardsRepeatableVsockSocketFlagsToTart() async throws {
    let fake = try FakeTart(customHome: true)
    defer { fake.remove() }
    let client = self.client(over: fake)
    defer { try? FileManager.default.removeItem(at: client.environment.paths.home) }
    try FileManager.default.createDirectory(at: client.environment.paths.vmDirectory("dev"), withIntermediateDirectories: true)

    let process = try client.launch(
      RunOptions(name: "dev", vsockSocketPorts: [4000, 60_000]),
      logFile: fake.directory.appendingPathComponent("run.log"))
    _ = await process.waitForExit()

    #expect(fake.recorded("args-run.txt") == "run\ndev\n--vsock-socket\n4000\n--vsock-socket\n60000\n")
  }

  @Test func invalidPortsAreRefusedBeforeStartingTart() throws {
    let fake = try FakeTart(customHome: true)
    defer { fake.remove() }
    #expect(throws: TartError.self) {
      try fake.client.launch(RunOptions(name: "dev", vsockSocketPorts: [8080]),
        logFile: fake.directory.appendingPathComponent("run.log"))
    }
    #expect(fake.recorded("args-run.txt").isEmpty)
  }

  @Test func launchWithoutPortsSkipsThePreflightEntirely() async throws {
    let fake = try FakeTart(customHome: true)
    defer { fake.remove() }
    // No VM directory exists; vsock off keeps the launch path byte-for-byte as before.
    let process = try fake.client.launch(
      RunOptions(name: "dev"),
      logFile: fake.directory.appendingPathComponent("run.log"))
    _ = await process.waitForExit()

    #expect(fake.recorded("args-run.txt") == "run\ndev\n")
  }
}
