import Foundation
import Testing

@testable import TarteletteCore

@Suite("Vsock sockets")
struct VsockSocketsTests {
  /// A VM directory with a path short enough for `sockaddr_un.sun_path` once the socket
  /// name is appended (the system temporary directory's UUID names are longer than that).
  private func makeVMDirectory(permissions: Int = 0o755) throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/tvsock-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    return url
  }

  @Test func socketNameAndPath() throws {
    let directory = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(VsockSockets.socketName(for: 4000) == "vsock-4000.sock")
    #expect(VsockSockets.socketPath(in: directory, for: 4000) == directory.appendingPathComponent("vsock-4000.sock").path)
  }

  @Test func rejectsPortsTartRefuses() {
    #expect(VsockSockets.portProblems(for: [4000, 60_000]).isEmpty)
    #expect(VsockSockets.portProblems(for: [0]).count == 1)
    #expect(VsockSockets.portProblems(for: [UInt32.max]).count == 1)
    #expect(VsockSockets.portProblems(for: [8080]).count == 1)
    #expect(VsockSockets.portProblems(for: [4000, 4000]).count == 1)
    #expect(VsockSockets.portProblems(for: [0, 8080, 8080, UInt32.max]).count == 4)
  }

  @Test func argumentsStayUnchangedWithoutPorts() {
    #expect(!RunOptions(name: "vm").arguments.contains("--vsock-socket"))
    #expect(RunOptions(name: "vm", vsockSocketPorts: []).arguments == RunOptions(name: "vm").arguments)
  }

  @Test func argumentsRepeatTheFlagPerPort() {
    let args = RunOptions(name: "vm", vsockSocketPorts: [4000, 60_000]).arguments
    let flags = args.indices.filter { args[$0] == "--vsock-socket" }
    #expect(flags.count == 2)
    #expect(flags.map { args[$0 + 1] } == ["4000", "60000"])
  }

  @Test func portProblemsBlockLaunching() {
    #expect(!RunOptions(name: "vm", vsockSocketPorts: [8080]).isLaunchable)
    #expect(!RunOptions(name: "vm", vsockSocketPorts: [4000, 4000]).isLaunchable)
    #expect(RunOptions(name: "vm", vsockSocketPorts: [4000]).isLaunchable)
  }

  @Test func decodingProfilesWithoutTheKeyKeepsVsockOff() throws {
    let legacy = try JSONEncoder().encode(RunOptions(name: "vm"))
    #expect(String(data: legacy, encoding: .utf8)?.contains("vsockSocketPorts") == false)
    let decoded = try JSONDecoder().decode(RunOptions.self, from: legacy)
    #expect(decoded.vsockSocketPorts == nil)
    #expect(decoded.vsockPorts.isEmpty)
    #expect(decoded == RunOptions(name: "vm"))
  }

  @Test func roundTripsPortsThroughProfiles() throws {
    let options = RunOptions(name: "vm", vsockSocketPorts: [4000, 60_000])
    let decoded = try JSONDecoder().decode(RunOptions.self, from: JSONEncoder().encode(options))
    #expect(decoded == options)
    #expect(decoded.vsockPorts == [4000, 60_000])
  }

  @Test func preflightAcceptsFreePathsInAnOwnedLocalDirectory() throws {
    let directory = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000, 60_000])
        == [
          directory.appendingPathComponent("vsock-4000.sock").path,
          directory.appendingPathComponent("vsock-60000.sock").path,
        ])
  }

  @Test func preflightSkipsEverythingWithoutPorts() throws {
    #expect(try VsockSockets.preflight(vmDirectory: URL(fileURLWithPath: "/nonexistent"), ports: []) == [])
  }

  @Test func preflightRejectsMissingDirectory() throws {
    let directory = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let missing = directory.appendingPathComponent("absent", isDirectory: true)

    #expect(throws: VsockSockets.PreflightError.vmDirectoryMissing(missing.path)) {
      try VsockSockets.preflight(vmDirectory: missing, ports: [4000])
    }
  }

  @Test func preflightRejectsForeignDirectoryOwner() throws {
    let directory = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(throws: VsockSockets.PreflightError.vmDirectoryNotOwnedByCurrentUser(directory.path)) {
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000], currentUID: getuid() + 1)
    }
  }

  @Test func preflightRejectsDirectoriesOthersMayWrite() throws {
    for permissions in [0o775, 0o777] {
      let directory = try makeVMDirectory(permissions: permissions)
      defer { try? FileManager.default.removeItem(at: directory) }

      #expect(throws: VsockSockets.PreflightError.vmDirectoryWritableByOthers(directory.path)) {
        try VsockSockets.preflight(vmDirectory: directory, ports: [4000])
      }
    }
  }

  @Test func preflightRejectsOccupiedPaths() throws {
    let directory = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let occupied = directory.appendingPathComponent("vsock-4000.sock")

    // A regular file.
    try Data("x".utf8).write(to: occupied)
    #expect(throws: VsockSockets.PreflightError.pathOccupied(occupied.path)) {
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000])
    }
    try FileManager.default.removeItem(at: occupied)

    // A dangling symlink still counts: lstat reports the link itself.
    try FileManager.default.createSymbolicLink(atPath: occupied.path, withDestinationPath: occupied.path + "-missing")
    #expect(throws: VsockSockets.PreflightError.pathOccupied(occupied.path)) {
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000])
    }
    try FileManager.default.removeItem(at: occupied)

    // A directory.
    try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
    #expect(throws: VsockSockets.PreflightError.pathOccupied(occupied.path)) {
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000])
    }
  }

  @Test func preflightRejectsPathsTooLongForTheKernel() throws {
    let root = try makeVMDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // Extend the path with real directories until the socket no longer fits in sockaddr_un.
    var directory = root
    while VsockSockets.socketPath(in: directory, for: 4000).utf8.count <= VsockSockets.maximumSocketPathLength {
      let deeper = directory.appendingPathComponent(String(repeating: "a", count: 40), isDirectory: true)
      try FileManager.default.createDirectory(at: deeper, withIntermediateDirectories: true)
      directory = deeper
    }

    #expect(throws: VsockSockets.PreflightError.pathTooLong(VsockSockets.socketPath(in: directory, for: 4000))) {
      try VsockSockets.preflight(vmDirectory: directory, ports: [4000])
    }
  }

  @Test func localityCheck() {
    #expect(VsockSockets.isLocalFileSystem(FileManager.default.temporaryDirectory.path))
    #expect(!VsockSockets.isLocalFileSystem("/nonexistent-\(UUID().uuidString)"))
  }
}
