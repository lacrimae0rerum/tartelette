import Foundation
import Testing

@testable import TarteletteCore

@Suite("Post-set read-back verification")
struct SetVerificationTests {
  private func config(
    macAddress: String? = "6e:ea:20:d0:59:75",
    width: Int = 1920,
    height: Int = 1080,
    unit: String? = "px",
    pixelsPerInch: Int? = nil
  ) throws -> VMConfigFile {
    var display: [String: Any] = ["width": width, "height": height]
    if let unit { display["unit"] = unit }
    if let pixelsPerInch { display["pixelsPerInch"] = pixelsPerInch }
    var object: [String: Any] = [
      "os": "darwin", "cpuCount": 4, "memorySize": 8 * 1024 * 1024 * 1024, "display": display,
    ]
    if let macAddress { object["macAddress"] = macAddress }
    return try JSONDecoder().decode(VMConfigFile.self, from: JSONSerialization.data(withJSONObject: object))
  }

  @Test func macAndDisplayThatWereSavedReadBackCleanly() throws {
    let options = SetOptions(name: "vm", display: "2880x1800px@144", macAddress: "AA:BB:CC:DD:EE:FF")
    let config = try config(
      macAddress: "aa:bb:cc:dd:ee:ff", width: 2880, height: 1800, unit: "px", pixelsPerInch: 144)
    #expect(SetVerification.problems(applied: options, readBack: config).isEmpty)
  }

  @Test func macAddressThatDidNotChangeIsReported() throws {
    let options = SetOptions(name: "vm", macAddress: "AA:BB:CC:DD:EE:FF")
    let config = try config(macAddress: "6e:ea:20:d0:59:75")
    let problems = SetVerification.problems(applied: options, readBack: config)
    #expect(problems == ["The MAC address didn't change: the VM still reports 6e:ea:20:d0:59:75."])
  }

  @Test func displayWithDensityMustSurviveTheRoundTrip() throws {
    let options = SetOptions(name: "vm", display: "2880x1800px@144")
    let cleared = try config(width: 2880, height: 1800, unit: "px", pixelsPerInch: nil)
    #expect(
      SetVerification.problems(applied: options, readBack: cleared)
        == ["The pixel density is still the default (72), not 144 pixels per inch."])
    let changed = try config(width: 2880, height: 1800, unit: "px", pixelsPerInch: 109)
    #expect(
      SetVerification.problems(applied: options, readBack: changed)
        == ["The pixel density is still 109 pixels per inch, not 144 pixels per inch."])
  }

  @Test func displayWithoutDensityMustComeBackUnset() throws {
    let options = SetOptions(name: "vm", display: "1920x1080px")
    let clean = try config(width: 1920, height: 1080, unit: "px", pixelsPerInch: nil)
    #expect(SetVerification.problems(applied: options, readBack: clean).isEmpty)
    let stillDense = try config(width: 1920, height: 1080, unit: "px", pixelsPerInch: 144)
    #expect(
      SetVerification.problems(applied: options, readBack: stillDense)
        == ["The pixel density is still 144 pixels per inch, not the default (72)."])
  }

  @Test func unitAndDimensionsAreChecked() throws {
    let options = SetOptions(name: "vm", display: "1920x1080pt")
    let config = try config(width: 1920, height: 1200, unit: "px", pixelsPerInch: nil)
    #expect(
      SetVerification.problems(applied: options, readBack: config)
        == ["The display height is still 1200, not 1080.", "The display unit is still pixels, not points."])
  }

  @Test func anUnreadableConfigurationIsReported() {
    let options = SetOptions(name: "vm", macAddress: "6e:ea:20:d0:59:75")
    #expect(
      SetVerification.problems(applied: options, readBack: nil)
        == ["Tartelette couldn't re-read the VM's configuration after saving it."])
  }

  @Test func displaySpecParsesLikeTart() {
    #expect(DisplaySpec("2880x1800px@144") == DisplaySpec(width: 2880, height: 1800, unit: "px", pixelsPerInch: 144))
    #expect(DisplaySpec("1200x800") == DisplaySpec(width: 1200, height: 800, unit: nil, pixelsPerInch: nil))
    #expect(DisplaySpec("1200x800pt") == DisplaySpec(width: 1200, height: 800, unit: "pt", pixelsPerInch: nil))
    #expect(DisplaySpec(nil) == nil)
    #expect(DisplaySpec("") == nil)
    #expect(DisplaySpec("2880x1800px@0") == nil)
    #expect(DisplaySpec("2880x1800px@not-a-number") == nil)
    #expect(DisplaySpec("x1800px@144") == nil)
    #expect(DisplaySpec("1920x@144") == nil)
  }
}
