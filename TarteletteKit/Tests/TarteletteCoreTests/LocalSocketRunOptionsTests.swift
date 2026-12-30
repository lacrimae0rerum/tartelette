import Darwin
import Foundation
import Testing

@testable import TarteletteCore

@Suite("RunOptions local-socket (--net-fd) mode")
struct RunOptionsLocalSocketTests {
  @Test func launchArgumentsIncludeTheDescriptorOnlyWhenGiven() {
    var options = RunOptions(name: "vm")
    options.network = .localSocket(peer: "/tmp/peer.sock")

    // Previews can't know a descriptor, so plain `arguments` omits the flag entirely rather
    // than inventing a misleading one.
    #expect(!options.arguments.contains("--net-fd"))

    let argv = options.arguments(netFileDescriptor: 3)
    #expect(argv.contains("--net-fd"))
    #expect(argv[argv.index(after: argv.firstIndex(of: "--net-fd")!)] == "3")
  }

  @Test func localSocketExcludesEveryOtherNetworkFlag() {
    // Tart rejects --net-fd combined with --net-bridged/--net-softnet/--net-host; the enum
    // carries only one mode, so its argv can never mix them.
    let options = RunOptions(name: "vm", network: .localSocket(peer: "/tmp/peer.sock"))
    let argv = options.arguments(netFileDescriptor: 3)

    #expect(!argv.contains("--net-bridged"))
    #expect(!argv.contains("--net-softnet"))
    #expect(!argv.contains("--net-host"))
    #expect(!argv.contains("--net-softnet-allow"))
  }

  @Test func profileRoundTripKeepsThePeerPath() throws {
    let options = RunOptions(name: "vm", network: .localSocket(peer: "/tmp/peer.sock"))
    let data = try JSONEncoder().encode(options)
    let decoded = try JSONDecoder().decode(RunOptions.self, from: data)

    guard case .localSocket(let peer) = decoded.network else {
      Issue.record("expected localSocket after round trip, got \(decoded.network)")
      return
    }
    #expect(peer == "/tmp/peer.sock")
  }

  @Test func tartCommandLineNeverInventsADescriptor() {
    // The command line is copy-pasteable UI: for this mode it must not contain a made-up
    // `--net-fd N` that would fail in a terminal.
    let options = RunOptions(name: "vm", network: .localSocket(peer: "/tmp/peer.sock"))
    let line = TartCommand.run(options).commandLine
    #expect(!line.contains("--net-fd"))
  }
}

@Suite("Local datagram peer safety checks")
struct LocalDatagramPeerTests {
  @Test func rejectsEmptyAndRelativePaths() {
    #expect(LocalDatagramPeer.problem(for: "") != nil)
    #expect(LocalDatagramPeer.problem(for: "peer.sock") != nil)
  }

  @Test func rejectsMissingPeers() {
    #expect(LocalDatagramPeer.problem(for: "/private/tmp/definitely-missing-peer.sock") != nil)
  }

  @Test func rejectsRegularFiles() throws {
    let path = NSTemporaryDirectory() + "plain-\(UUID().uuidString.prefix(12))"
    try Data().write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }

    let problem = LocalDatagramPeer.problem(for: path)
    #expect(problem?.contains("isn't a Unix socket") == true)
  }

  @Test func rejectsSymlinksEvenToPointingAtARealSocket() throws {
    let real = try Self.makePeerSocket(name: "real")
    defer { try? FileManager.default.removeItem(atPath: real) }
    let link = NSTemporaryDirectory() + "link-\(UUID().uuidString.prefix(12))"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
    defer { try? FileManager.default.removeItem(atPath: link) }

    #expect(LocalDatagramPeer.problem(for: link) != nil)
  }

  @Test func acceptsASocketThisUserOwns() throws {
    let real = try Self.makePeerSocket(name: "ok")
    defer { try? FileManager.default.removeItem(atPath: real) }

    #expect(LocalDatagramPeer.problem(for: real) == nil)
    #expect(LocalDatagramPeer.problem(for: real + "\0suffix") != nil)
    #expect(LocalDatagramPeer.problem(for: "/" + String(repeating: "é", count: 52)) != nil)
  }

  /// Binds a real Unix datagram socket and returns its path.
  static func makePeerSocket(name: String) throws -> String {
    let path = NSTemporaryDirectory() + name + "-\(UUID().uuidString.suffix(8))"
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
    defer { close(fd) }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
    let length = socklen_t(pathOffset + bytes.count)
    try bytes.withUnsafeBufferPointer { source in
      try withUnsafeMutableBytes(of: &address) { raw in
        raw.baseAddress!.advanced(by: pathOffset).copyMemory(from: source.baseAddress!, byteCount: source.count)
        guard bind(fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), length) == 0 else {
          throw NSError(domain: "bind", code: Int(errno))
        }
      }
    }
    return path
  }
}
