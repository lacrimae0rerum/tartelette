import Foundation
import Testing
import TarteletteKit
@testable import Tartelette

/// FIX-08 · an independent image stays listed next to a tag (the filter used to hide every digest
/// as soon as any tag existed), and the counter counts what the section lists.
@Suite("ImagesView: visible images and counter")
struct ImagesViewLogicTests {
  private func image(_ name: String) -> VMListing {
    VMListing(name: name, source: .oci, diskGB: nil, sizeGB: nil, lastAccessed: nil, state: .stopped)
  }

  @Test func independentDigestStaysVisibleNextToATag() {
    let images = [image("ghcr.io/acme/macos:latest"), image("ghcr.io/other/ubuntu@sha256:abc")]

    #expect(
      ImagesView.displayedImages(images, showsDigests: false).map(\.name)
        == ["ghcr.io/acme/macos:latest", "ghcr.io/other/ubuntu@sha256:abc"])
    #expect(ImagesView.displayedImages(images, showsDigests: true).count == 2)
    #expect(ImagesView.subtitle(count: 2, ociCacheBytes: nil) == "2 images")
  }

  @Test func onlyTheExactLinkedDigestIsHidden() throws {
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let repo = "reg.io:5000/ns/repo"
    let dir = cache.appendingPathComponent(repo, isDirectory: true)
    let linked = dir.appendingPathComponent("sha256:abc")
    try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
    let names = [repo + ":latest", repo + ":stable", repo + "@sha256:abc", repo + "@sha256:def"]
    let images = names.map(image)
    #expect(ImagesView.displayedImages(images, showsDigests: false, cache: cache).count == 4)
    for tag in ["latest", "stable"] {
      try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(tag), withDestinationURL: linked)
    }
    #expect(ImagesView.displayedImages(images, showsDigests: false, cache: cache).map(\.name) == [names[0], names[1], names[3]])
    #expect(ImagesView.displayedImages(images, showsDigests: true, cache: cache).count == 4)
    #expect(ImagesView.displayedImages(images, showsDigests: false, cache: cache, query: "ABC").map(\.name) == [names[2]])
  }

  @Test func digestOnlyListsShowTheirDigests() {
    let images = [image("ghcr.io/other/ubuntu@sha256:abc")]

    #expect(ImagesView.displayedImages(images, showsDigests: false).map(\.name) == images.map(\.name))
    #expect(ImagesView.subtitle(count: 1, ociCacheBytes: nil) == "1 image")
  }

  @Test func repositoryParsingKeepsRegistryPorts() {
    #expect(ImagesView.repository(of: "reg.io:5000/ns/repo:tag") == "reg.io:5000/ns/repo")
    #expect(ImagesView.repository(of: "reg.io:5000/ns/repo@sha256:abc") == "reg.io:5000/ns/repo")
    #expect(ImagesView.repository(of: "ubuntu") == "ubuntu")
  }

  @Test func subtitleCountsAndSizesWhatIsShown() {
    #expect(ImagesView.subtitle(count: 0, ociCacheBytes: nil) == "No downloaded images")
    #expect(ImagesView.subtitle(count: 1, ociCacheBytes: 1_234_567_890).hasPrefix("1 image · "))
  }
}
