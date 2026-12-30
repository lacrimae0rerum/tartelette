import Foundation
import Testing

@testable import TarteletteCLI
import TarteletteCore
import Darwin

@Suite("Local --net-fd transport", .serialized)
struct LocalDatagramSocketTests {
  // MARK: - Bidirectional datagrams

  @Test func datagramsFlowInBothDirections() throws {
    let peer = try PeerSocket()
    defer { peer.remove() }
    let socket = try LocalDatagramSocket(peerPath: peer.path)

    // Tart → peer: a write on the connected socket lands at the peer as one datagram.
    let outgoing = Data("frame-from-vm".utf8)
    try outgoing.withUnsafeBytes { buffer in
      let sent = Darwin.send(socket.fileDescriptor, buffer.baseAddress, buffer.count, 0)
      try #require(sent == outgoing.count)
    }
    #expect(try Self.receive(peer.fileDescriptor) == outgoing)

    // Peer → Tart: a datagram to the bound path is read from the same descriptor.
    let incoming = Data("frame-to-vm".utf8)
    try Self.sendDatagram(incoming, from: peer.fileDescriptor, toPath: socket.boundPath)
    #expect(try Self.receive(socket.fileDescriptor) == incoming)

    socket.cleanup()
  }

  @Test func missingPeerThrowsAndLeavesNothingBehind() {
    let before = Self.privateFolders()
    #expect(throws: (any Error).self) {
      _ = try LocalDatagramSocket(peerPath: "/private/tmp/tartelette-no-such-peer.sock")
    }
    #expect(Self.privateFolders().subtracting(before).isEmpty, "failed creation must clean up its folder")
  }

  @Test func failedSpawnCleansUp() throws {
    let before = Self.privateFolders()
    let peer = try PeerSocket()
    defer { peer.remove() }
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let client = TartClient(environment: TartEnvironment(executable: missing))
    let options = RunOptions(name: "test", network: .localSocket(peer: peer.path))
    let log = missing.appendingPathExtension("log")
    defer { try? FileManager.default.removeItem(at: log) }
    #expect(throws: TartError.self) { try client.launch(options, logFile: log) }
    #expect(FileManager.default.fileExists(atPath: log.path))
    #expect(Self.privateFolders().subtracting(before).isEmpty)
    #expect(FileManager.default.fileExists(atPath: peer.path))
  }

  @Test func cleanupRemovesOnlyItsOwnFile() throws {
    let peer = try PeerSocket()
    defer { peer.remove() }
    let socket = try LocalDatagramSocket(peerPath: peer.path)

    // A file this object didn't create, even inside its own private folder, survives cleanup;
    // and the peer is never touched.
    let foreign = socket.directory.appendingPathComponent("foreign.sock").path
    try Data().write(to: URL(fileURLWithPath: foreign))
    defer { unlink(foreign); rmdir(socket.directory.path) }

    socket.cleanup()

    #expect(!FileManager.default.fileExists(atPath: socket.boundPath))
    #expect(FileManager.default.fileExists(atPath: foreign), "cleanup must not remove files it doesn't own")
    #expect(FileManager.default.fileExists(atPath: peer.path), "cleanup must not remove the peer's socket")

    // Repeated cleanup is harmless.
    socket.cleanup()
  }

  // MARK: - Descriptor inheritance through spawn

  @Test func inheritedDescriptorCarriesDatagramsBothWaysAndCleansUpOnExit() async throws {
    let peer = try PeerSocket()
    defer { peer.remove() }
    let socket = try LocalDatagramSocket(peerPath: peer.path)

    // Bound the child read as well as the parent's receive.
    let logFile = URL(fileURLWithPath: NSTemporaryDirectory() + "netfd-echo-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: logFile) }
    let process = try RunningVMProcess.spawn(
      executable: URL(fileURLWithPath: "/usr/bin/perl"),
      arguments: ["-e", #"alarm 6; open(my $fh, "+<&=3") or die $!; syswrite($fh, "PING"); sysread($fh, my $data, 4); print $data;"#],
      environment: [:],
      logFile: logFile,
      commandLine: "echo via fd 3",
      vmName: "test",
      inheritedFile: (source: socket.fileDescriptor, target: LocalDatagramSocket.inheritedDescriptor),
      onExit: { socket.cleanup() }
    )

    // Outgoing: the child's write arrives at the peer as a datagram.
    #expect(try Self.receive(peer.fileDescriptor) == Data("PING".utf8))

    // Incoming: a datagram to the bound path is read by the child and logged.
    try Self.sendDatagram(Data("PONG".utf8), from: peer.fileDescriptor, toPath: socket.boundPath)

    let exit = await process.waitForExit()
    #expect(exit == 0, "child should exit cleanly")

    let log = try String(contentsOfFile: logFile.path, encoding: .utf8)
    #expect(log.contains("PONG"), "the child must receive the datagram on the inherited descriptor")

    // Exit ran the cleanup hook: the transport's own file is gone, the peer's is not.
    #expect(!FileManager.default.fileExists(atPath: socket.boundPath))
    #expect(FileManager.default.fileExists(atPath: peer.path))
  }

  @Test func cleanupRunsWhenTheProcessIsCancelled() async throws {
    let peer = try PeerSocket()
    defer { peer.remove() }
    let socket = try LocalDatagramSocket(peerPath: peer.path)

    let logFile = URL(fileURLWithPath: NSTemporaryDirectory() + "netfd-sleep-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: logFile) }
    let process = try RunningVMProcess.spawn(
      executable: URL(fileURLWithPath: "/bin/sleep"),
      arguments: ["10"],
      environment: [:],
      logFile: logFile,
      commandLine: "sleep 10",
      vmName: "test",
      inheritedFile: (source: socket.fileDescriptor, target: LocalDatagramSocket.inheritedDescriptor),
      onExit: { socket.cleanup() }
    )

    kill(process.pid, SIGKILL)
    let exit = await process.waitForExit()
    #expect(exit == 128 + SIGKILL)

    #expect(!FileManager.default.fileExists(atPath: socket.boundPath), "killing the holder must tear the socket down")
    #expect(!FileManager.default.fileExists(atPath: socket.directory.path))
    #expect(FileManager.default.fileExists(atPath: peer.path), "the peer's socket survives the cancellation")
  }

  @Test func spawnedChildrenGetNoDescriptorUnlessItIsInherited() async throws {
    // POSIX_SPAWN_CLOEXEC_DEFAULT keeps every descriptor closed except the ones the spawn
    // sets up: fd 3 exists exactly when it is inherited, never by accident.
    let logFile = URL(fileURLWithPath: NSTemporaryDirectory() + "netfd-probe-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: logFile) }
    let process = try RunningVMProcess.spawn(
      executable: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", "test -e /dev/fd/3 && printf HAS || printf NONE"],
      environment: [:],
      logFile: logFile,
      commandLine: "sh -c 'test -e /dev/fd/3 …'",
      vmName: "test"
    )
    let exit = await process.waitForExit()
    #expect(exit == 0)
    let log = try String(contentsOfFile: logFile.path, encoding: .utf8)
    #expect(log.hasSuffix("NONE"), "an ordinary spawn must not leak descriptors into the child")
  }

  @Test func tartLaunchRejectsAMissingPeerBeforeSpawning() throws {
    let client = TartClient(environment: TartEnvironment(executable: URL(fileURLWithPath: "/opt/homebrew/bin/tart")))
    var options = RunOptions(name: "no-such-vm")
    options.network = .localSocket(peer: "/private/tmp/tartelette-no-such-peer.sock")

    let before = Self.privateFolders()
    #expect(throws: (any Error).self) {
      _ = try client.launch(options, logFile: URL(fileURLWithPath: NSTemporaryDirectory() + "netfd-reject.log"))
    }
    #expect(Self.privateFolders().subtracting(before).isEmpty)
  }

  @Test func genericCallsNeverFallBackToSharedNetworking() async throws {
    let client = TartClient(environment: TartEnvironment(executable: URL(fileURLWithPath: "/usr/bin/true")))
    let command = TartCommand.run(RunOptions(name: "test", network: .localSocket(peer: "/tmp/peer.sock")))
    await #expect(throws: TartError.self) { try await client.execute(command) }
    var events = [TartOperation.Event]()
    for await event in client.stream(command).events { events.append(event) }
    try #require(events.count == 1)
    guard case .finished(TartExitCode.usageError, _) = events[0] else {
      Issue.record("A plain stream must reject network descriptors")
      return
    }
  }

  private static func receive(_ fd: Int32) throws -> Data {
    var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    try #require(poll(&event, 1, 4000) > 0)
    var data = Data(count: 256)
    let count = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    try #require(count >= 0)
    return data.prefix(count)
  }


  /// Sends `data` from one datagram socket to a bound path.
  static func sendDatagram(_ data: Data, from descriptor: Int32, toPath path: String) throws {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
    try bytes.withUnsafeBufferPointer { source in
      try withUnsafeMutableBytes(of: &address) { raw in
        raw.baseAddress!.advanced(by: pathOffset).copyMemory(from: source.baseAddress!, byteCount: source.count)
        let length = socklen_t(pathOffset + source.count)
        let sent = data.withUnsafeBytes {
          Darwin.sendto(descriptor, $0.baseAddress, $0.count, 0,
                        raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), length)
        }
        guard sent == data.count else { throw NSError(domain: "sendto", code: Int(errno)) }
      }
    }
  }

  static func privateFolders() -> Set<String> {
    let base = FileManager.default.temporaryDirectory
    let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
    return Set(names.filter { $0.hasPrefix("nfd-") }.map { base.appendingPathComponent($0).path })
  }
}

/// A Unix datagram socket bound at a temporary path: the "local peer" of the tests.
struct PeerSocket {
  let path: String
  let fileDescriptor: Int32

  init() throws {
    // sun_path caps a Unix socket at 104 bytes, so keep the name short.
    let path = NSTemporaryDirectory() + "p-\(UUID().uuidString.suffix(6)).sock"
    try #require(path.utf8.count <= 103)
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
    self.path = path
    self.fileDescriptor = fd

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
    try bytes.withUnsafeBufferPointer { source in
      try withUnsafeMutableBytes(of: &address) { raw in
        raw.baseAddress!.advanced(by: pathOffset).copyMemory(from: source.baseAddress!, byteCount: source.count)
        let length = socklen_t(pathOffset + source.count)
        guard bind(fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), length) == 0 else {
          close(fd)
          throw NSError(domain: "bind", code: Int(errno))
        }
      }
    }
  }

  func remove() {
    close(fileDescriptor)
    try? FileManager.default.removeItem(atPath: path)
  }
}
