import Testing

@testable import TarteletteCore

@Suite("MAC address validation")
struct MACAddressTests {
  @Test func acceptsUnicastAddresses() {
    #expect(MACAddressValidation.normalizedUnicast("AA:BB:CC:DD:EE:FF") == "aa:bb:cc:dd:ee:ff")
    #expect(MACAddressValidation.normalizedUnicast("00:00:00:00:00:00") == "00:00:00:00:00:00")
    #expect(MACAddressValidation.normalizedUnicast("6e:EA:20:d0:59:75") == "6e:ea:20:d0:59:75")
  }

  @Test func rejectsMulticastAndBroadcastAddresses() {
    #expect(MACAddressValidation.normalizedUnicast("01:02:03:04:05:06") == nil)
    #expect(MACAddressValidation.normalizedUnicast("33:44:55:66:77:88") == nil)
    #expect(MACAddressValidation.normalizedUnicast("FF:FF:FF:FF:FF:FF") == nil)
  }

  @Test func rejectsFormatsTartRejects() {
    #expect(MACAddressValidation.normalizedUnicast("AA-BB-CC-DD-EE-FF") == nil)
    #expect(MACAddressValidation.normalizedUnicast("aabbccddeeff") == nil)
    #expect(MACAddressValidation.normalizedUnicast("aa:bb:cc:dd:ee") == nil)
    #expect(MACAddressValidation.normalizedUnicast("aa:bb:cc:dd:ee:ff:00") == nil)
    #expect(MACAddressValidation.normalizedUnicast("gg:00:00:00:00:00") == nil)
    #expect(MACAddressValidation.normalizedUnicast("") == nil)
  }

  @Test func surroundingWhitespaceIsIgnored() {
    #expect(MACAddressValidation.normalizedUnicast("  aa:bb:cc:dd:ee:ff\n") == "aa:bb:cc:dd:ee:ff")
  }

  @Test func problemMirrorsTartsWording() {
    #expect(
      MACAddressValidation.problem(with: "01:02:03:04:05:06")
        == "“01:02:03:04:05:06” is not a valid unicast MAC address.")
    #expect(MACAddressValidation.problem(with: "AA:BB:CC:DD:EE:FF") == nil)
    // No address entered is not an invalid one.
    #expect(MACAddressValidation.problem(with: "") == nil)
    #expect(MACAddressValidation.problem(with: "  ") == nil)
  }
}
