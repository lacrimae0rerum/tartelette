import Foundation

/// MAC address validation with Tart's `--mac` rules (Virtualization.framework's
/// `VZMACAddress`): exactly six hex octets joined by colons — dash-separated or unseparated
/// octets are rejected — and the address must be unicast, i.e. the first octet's least
/// significant bit (the multicast flag) must be zero.
public enum MACAddressValidation {
  /// The canonical lowercase, colon-separated form of `text` when it is a valid unicast MAC
  /// address, ignoring surrounding whitespace; nil otherwise.
  public static func normalizedUnicast(_ text: String) -> String? {
    let octets = text.trimmingCharacters(in: .whitespacesAndNewlines)
      .split(separator: ":", omittingEmptySubsequences: false)
    guard octets.count == 6 else { return nil }
    var canonical: [String] = []
    for octet in octets {
      guard octet.count == 2, octet.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
      canonical.append(octet.lowercased())
    }
    guard let firstOctet = UInt8(canonical[0], radix: 16), firstOctet & 0x01 == 0 else { return nil }
    return canonical.joined(separator: ":")
  }

  /// A user-facing problem mirroring Tart's `--mac` error, or nil when the address is usable.
  /// Empty (or whitespace-only) input means "no address entered" and is never a problem.
  public static func problem(with text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard normalizedUnicast(trimmed) == nil else { return nil }
    return "“\(trimmed)” is not a valid unicast MAC address."
  }
}
