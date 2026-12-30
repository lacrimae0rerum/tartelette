import Testing

@testable import TarteletteCore

@Suite("Linux templates")
struct LinuxTemplateTests {
  @Test func templatesCloneTheCatalogUbuntuImage() throws {
    let base = try #require(ImageCatalog.images.first { $0.reference == LinuxTemplate.baseImageReference })
    #expect(base.operatingSystem == .linux)
    #expect(base.displayName == "Ubuntu")
  }

  /// The raw values are persisted with each template VM, so they must never change.
  @Test func rawValuesAreStable() {
    #expect(LinuxTemplate.allCases.map(\.rawValue) == ["docker", "k3s"])
    #expect(LinuxTemplate.allCases.map(\.displayName) == ["Docker", "k3s"])
  }
}
