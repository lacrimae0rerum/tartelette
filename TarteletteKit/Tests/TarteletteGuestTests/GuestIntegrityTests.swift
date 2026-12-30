import Foundation
import Testing

@testable import TarteletteGuest

/// Regression tests for audit findings 05, 07 and 15 (docs/audits/2026-12-30-tartelette.md):
/// partial copies announced as success, the Linux clipboard losing text behind URI lists and
/// suffix changes, and guest CPU time counted twice under nested virtualization.
@Suite struct GuestIntegrityTests {
  // MARK: 05 · Partial copies

  @Test func dotPrefixedNamesAllArriveAndOriginalsAreKept() async throws {
    let fixture = try ClipboardBridgeTests.makeFixture()
    defer { fixture.cleanUp() }
    let source = try TestFiles.temporaryDirectory("tartelette-integrity")
    defer { try? FileManager.default.removeItem(at: source) }
    let files = ["regular", ".hidden", "..double"].map { source.appendingPathComponent($0) }
    for file in files { try Data("input".utf8).write(to: file) }
    let dest = fixture.guestStaging.appendingPathComponent("dest")

    let result = try await GuestFileTransfer.send(files, to: fixture.endpoint, destination: dest.path, bridge: fixture.bridge)

    #expect(result.count == 3)
    #expect(Set(result.map { URL(fileURLWithPath: $0).lastPathComponent }) == ["regular", ".hidden", "..double"])
    #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("..double").path))
    // Host originals are never consumed by a copy.
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    // A complete transfer leaves no temporary extraction folder behind.
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? []
    #expect(leftovers.filter { $0.hasPrefix(".tartelette-") }.isEmpty)
  }

  @Test func failedMovesKeepOriginalsAndReportWhatStayedPending() async throws {
    let dir = try TestFiles.temporaryDirectory("tartelette-integrity")
    defer { try? FileManager.default.removeItem(at: dir) }
    // A guest `mv` that fails for one name, the way a full disk or a permission clash would.
    let mv = dir.appendingPathComponent("mv")
    try #"""
    #!/bin/sh
    case "$*" in *..double*) echo "mv: permission denied" >&2; exit 1 ;; *) exec /bin/mv "$@" ;; esac
    """#.write(to: mv, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mv.path)
    let source = dir.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let files = ["regular", "..double"].map { source.appendingPathComponent($0) }
    for file in files { try Data("input".utf8).write(to: file) }
    let dest = dir.appendingPathComponent("dest", isDirectory: true)
    try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
    let transport = LocalTransport(environment: ["PATH": dir.path + ":/usr/bin:/bin"])
    let endpoint = GuestEndpoint(vmName: "fake", os: .macOS, transport: transport)
    let bridge = ClipboardBridge(fileStagingDirectory: dir, options: .init(guestStagingRoot: dir.path))

    do {
      _ = try await GuestFileTransfer.send(files, to: endpoint, destination: dest.path, bridge: bridge)
      Issue.record("A partial copy must fail instead of announcing success.")
    } catch {
      #expect(error.localizedDescription.contains("stayed in"))
    }

    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("regular").path))
    #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("..double").path))
    // The pending item is not lost: it stays in the temporary folder the error names.
    let temporaries = ((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? [])
      .filter { $0.hasPrefix(".tartelette-") }
    try #require(temporaries.count == 1)
    #expect(
      FileManager.default.fileExists(
        atPath: dest.appendingPathComponent(temporaries[0]).appendingPathComponent("..double").path))
  }

  // MARK: 07 · Linux clipboard

  @Test func linuxHTTPSURLInAURIListIsKeptAsText() async throws {
    let linux = try FakeLinuxClipboard()
    defer { linux.cleanUp() }
    let staging = try TestFiles.temporaryDirectory("tartelette-host-staging")
    defer { try? FileManager.default.removeItem(at: staging) }
    let endpoint = GuestEndpoint(vmName: "linux", os: .linux, transport: linux.transport())
    let bridge = ClipboardBridge(fileStagingDirectory: staging)
    // A browser offers an HTTPS URL as plain text and as a URI list with no file:// URI in it.
    try Data("https://example.org/\n".utf8).write(to: linux.store.appendingPathComponent("text__plain"))
    try Data("https://example.org/\n".utf8).write(to: linux.store.appendingPathComponent("text__uri-list"))

    let payload = try #require(try await bridge.pullFromGuest(endpoint))

    #expect(payload.files.isEmpty)
    #expect(payload.data(for: ClipboardRepresentation.plainText) == Data("https://example.org/\n".utf8))
  }

  @Test func linuxFileURIListsStillTransferAsFiles() async throws {
    let linux = try FakeLinuxClipboard()
    defer { linux.cleanUp() }
    let staging = try TestFiles.temporaryDirectory("tartelette-host-staging")
    defer { try? FileManager.default.removeItem(at: staging) }
    let endpoint = GuestEndpoint(vmName: "linux", os: .linux, transport: linux.transport())
    let bridge = ClipboardBridge(fileStagingDirectory: staging)
    let file = linux.home.appendingPathComponent("note.txt")
    try Data("hello".utf8).write(to: file)
    try linux.own("text/uri-list", Data(file.absoluteString.utf8))

    let payload = try #require(try await bridge.pullFromGuest(endpoint))

    #expect(payload.files.map(\.lastPathComponent) == ["note.txt"])
  }

  @Test func linuxSuffixChangesPast64KiBAreDetected() async throws {
    let dir = try TestFiles.temporaryDirectory("tartelette-integrity")
    defer { try? FileManager.default.removeItem(at: dir) }
    let exe = dir.appendingPathComponent("wl-paste")
    try #"""
    #!/bin/sh
    case "$1" in
      --list-types) printf 'text/plain\n' ;;
      *) cat "$AUDIT_TEXT" ;;
    esac
    """#.write(to: exe, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
    let source = dir.appendingPathComponent("input")
    let transport = LocalTransport(
      environment: ["WAYLAND_DISPLAY": "fake", "PATH": dir.path + ":/usr/bin:/bin", "AUDIT_TEXT": source.path])
    let endpoint = GuestEndpoint(vmName: "fake", os: .linux, transport: transport)
    let bridge = ClipboardBridge(fileStagingDirectory: dir, options: .init(guestStagingRoot: dir.path))

    let prefix = String(repeating: "a", count: 65_536)
    try (prefix + "X").write(to: source, atomically: true, encoding: .utf8)
    let first = try await bridge.guestChangeCount(endpoint)
    try (prefix + "Y").write(to: source, atomically: true, encoding: .utf8)
    let second = try await bridge.guestChangeCount(endpoint)
    #expect(first != second)
    // A stable clipboard keeps a stable token.
    #expect(try await bridge.guestChangeCount(endpoint) == second)
  }

  @Test func linuxPNGChangesPastOneMiBAreDetected() async throws {
    let linux = try FakeLinuxClipboard()
    defer { linux.cleanUp() }
    let endpoint = GuestEndpoint(vmName: "linux", os: .linux, transport: linux.transport())
    let bridge = ClipboardBridge(fileStagingDirectory: linux.root)
    let prefix = Data(repeating: 42, count: 1_048_576)
    try linux.own("image/png", prefix + Data([1]))
    let first = try await bridge.guestChangeCount(endpoint)
    try linux.own("image/png", prefix + Data([2]))
    #expect(try await bridge.guestChangeCount(endpoint) != first)
  }

  // MARK: 15 · Guest CPU

  @Test func nestedGuestTimeIsCountedOnce() throws {
    // Deltas: user 100, idle 100 and guest 100 — guest already lives inside user, so 50 % busy.
    let sample = GuestMetricsCollector.parseLinux(
      "stat1:cpu 0 0 0 0 0 0 0 0 0 0\nstat2:cpu 100 0 0 100 0 0 0 0 100 0\n")
    let pct = try #require(sample.cpuPercent)
    #expect(abs(pct - 50) < 0.001)
  }

  @Test func procStatEdgeLines() throws {
    // Guest time at zero keeps the classic result.
    let plain = GuestMetricsCollector.parseLinux(
      "stat1:cpu 0 0 0 0 0 0 0 0 0 0\nstat2:cpu 100 0 0 100 0 0 0 0 0 0\n")
    #expect(abs((try #require(plain.cpuPercent)) - 50) < 0.001)
    // Short lines (4 fields) still work: user and idle both grow by 50.
    let short = GuestMetricsCollector.parseLinux("stat1:cpu 50 0 0 50\nstat2:cpu 100 0 0 100\n")
    #expect(abs((try #require(short.cpuPercent)) - 50) < 0.001)
    // Counters that restart read as 0 %, not as a huge busy share.
    let restart = GuestMetricsCollector.parseLinux("stat1:cpu 900 0 0 900\nstat2:cpu 50 0 0 50\n")
    #expect(restart.cpuPercent == 0)
    // Mismatched field counts stay invalid.
    let mismatch = GuestMetricsCollector.parseLinux("stat1:cpu 1 2 3 4\nstat2:cpu 1 2 3 4 0 0 0 0 0 0\n")
    #expect(mismatch.cpuPercent == nil)
  }
}
