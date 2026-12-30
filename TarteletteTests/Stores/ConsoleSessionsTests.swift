import Foundation
import Testing
import TarteletteKit
@testable import Tartelette

/// FIX-05 · console output follows the VM's identity (its inventory and its directory's
/// fingerprint), not its name: a recreated or homonymous VM never picks up another VM's session,
/// while a renamed VM keeps its output.
@MainActor
@Suite("Console sessions by VM identity")
struct ConsoleSessionsTests {
  private let fm = FileManager.default

  private func makeInventory() -> TartPaths {
    TartPaths(home: fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
  }

  private func makeVM(_ paths: TartPaths, _ name: String) throws {
    try fm.createDirectory(at: paths.vmDirectory(name), withIntermediateDirectories: true)
  }

  @Test func keepsTheSessionWhileTheVMStaysItself() throws {
    let paths = makeInventory()
    defer { try? fm.removeItem(at: paths.home) }
    try makeVM(paths, "dev")
    #expect(ConsoleSessions.session(for: "dev", paths: paths) === ConsoleSessions.session(for: "dev", paths: paths))
  }

  @Test func recreatedVMStartsAFreshSession() throws {
    let paths = makeInventory()
    defer { try? fm.removeItem(at: paths.home) }
    try makeVM(paths, "dev")
    let first = ConsoleSessions.session(for: "dev", paths: paths)
    try fm.removeItem(at: paths.vmDirectory("dev"))
    try makeVM(paths, "dev")
    #expect(ConsoleSessions.session(for: "dev", paths: paths) !== first)
  }

  @Test func renamedVMKeepsItsOutput() throws {
    let paths = makeInventory()
    defer { try? fm.removeItem(at: paths.home) }
    try makeVM(paths, "old")
    let session = ConsoleSessions.session(for: "old", paths: paths)
    try fm.moveItem(at: paths.vmDirectory("old"), to: paths.vmDirectory("new"))
    #expect(ConsoleSessions.session(for: "new", paths: paths) === session)
  }

  @Test func homonymousVMsInDifferentInventoriesDontShareASession() throws {
    let first = makeInventory()
    let second = makeInventory()
    defer { try? fm.removeItem(at: first.home); try? fm.removeItem(at: second.home) }
    try makeVM(first, "dev")
    try makeVM(second, "dev")
    #expect(ConsoleSessions.session(for: "dev", paths: first) !== ConsoleSessions.session(for: "dev", paths: second))
  }

  @Test func vanishedVMGetsAStableFallbackSessionUntilRecreated() throws {
    let paths = makeInventory()
    defer { try? fm.removeItem(at: paths.home) }
    try makeVM(paths, "dev")
    _ = ConsoleSessions.session(for: "dev", paths: paths)
    try fm.removeItem(at: paths.vmDirectory("dev"))
    // The directory is gone but its name hasn't been reused by a new directory yet: the fallback
    // session is stable, so the view doesn't flash empty.
    let vanished = ConsoleSessions.session(for: "dev", paths: paths)
    #expect(ConsoleSessions.session(for: "dev", paths: paths) === vanished)
    try makeVM(paths, "dev")
    #expect(ConsoleSessions.session(for: "dev", paths: paths) !== vanished)
  }
}
