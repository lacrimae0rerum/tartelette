import Foundation
import Testing
import TarteletteKit

@testable import Tartelette

/// The Template tab's key handling: the pair is written only where the user chose, with
/// safe permissions, and only its public half would reach the guest.
@Suite("Template VM form")
struct TemplateVMTests {
  private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("tartelette-template-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test func generatesThePairOnlyAtTheChosenDestination() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("tartelette-dev")

    let publicKey = try TemplateSSHKey.generate(at: destination, comment: "tartelette/dev")

    #expect(publicKey.hasPrefix("ssh-ed25519 "))
    #expect(publicKey.contains(" tartelette/dev"))
    // The private key is a new file, readable only by this user, exactly where asked.
    let privateKey = try String(contentsOf: destination, encoding: .utf8)
    #expect(privateKey.contains("OPENSSH PRIVATE KEY"))
    let permissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)
    // The public key next to it is the one the recipe authorizes in the guest.
    #expect(
      try String(contentsOf: destination.appendingPathExtension("pub"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines) == publicKey)
  }

  @Test func refusesToOverwriteAnExistingPrivateKey() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("tartelette-dev")
    try "not a key".write(to: destination, atomically: true, encoding: .utf8)

    do {
      _ = try TemplateSSHKey.generate(at: destination, comment: "tartelette/dev")
      Issue.record("expected TemplateSSHKey to refuse to overwrite")
    } catch let error as TemplateSSHKey.KeyError {
      guard case .destinationExists = error else {
        Issue.record("unexpected \(String(describing: error))")
        return
      }
      #expect(error.localizedDescription.contains("already exists") == true)
    }
  }

  @Test func retryOnlyMatchesTheOriginalCloneAndRecipe() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = TartPaths(home: directory)
    let target = paths.vmDirectory("dev")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let original = try #require(TemplateClone(.docker, name: "dev", paths: paths))
    #expect(original == TemplateClone(.docker, name: "dev", paths: paths))
    #expect(original != TemplateClone(.k3s, name: "dev", paths: paths))
    try FileManager.default.moveItem(at: target, to: paths.vmDirectory("old"))
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    #expect(original != TemplateClone(.docker, name: "dev", paths: paths))
    #expect(original != TemplateClone(.docker, name: "old", paths: paths))
  }

  @Test func danglingPublicKeyLinkIsNeverFollowed() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("dev")
    let other = directory.appendingPathComponent("other")
    try FileManager.default.createSymbolicLink(at: destination.appendingPathExtension("pub"), withDestinationURL: other)
    #expect(throws: TemplateSSHKey.KeyError.self) { try TemplateSSHKey.generate(at: destination, comment: "test") }
    #expect(!FileManager.default.fileExists(atPath: other.path))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test func reportsWhenTheDestinationCannotBeWritten() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    // A folder that doesn't exist: ssh-keygen fails, and the flow never picks another spot.
    let destination = directory.appendingPathComponent("missing-folder").appendingPathComponent("k1")

    do {
      _ = try TemplateSSHKey.generate(at: destination, comment: "tartelette/dev")
      Issue.record("expected TemplateSSHKey to fail on an unwritable destination")
    } catch let error as TemplateSSHKey.KeyError {
      #expect(error.localizedDescription.contains("key pair") == true)
    }
  }
}
