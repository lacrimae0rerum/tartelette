import Foundation

/// Verifies, by re-reading `config.json`, that a completed `tart set` actually saved what was
/// asked. Earlier releases can silently misread an unsupported density suffix. A mismatch
/// must be reported even when the command exits successfully.
///
/// Callers pass the exact `SetOptions` that were applied and the configuration read back
/// afterwards (e.g. `TartClient.configuration(of:)`).
public enum SetVerification {
  /// User-facing problems found by re-reading the VM's configuration after `tart set`.
  public static func problems(applied options: SetOptions, readBack config: VMConfigFile?) -> [String] {
    guard let config else {
      return ["Tartelette couldn't re-read the VM's configuration after saving it."]
    }
    var problems: [String] = []

    if let requested = options.macAddress.flatMap(MACAddressValidation.normalizedUnicast) {
      let stored = config.macAddress.flatMap(MACAddressValidation.normalizedUnicast)
      if stored != requested {
        problems.append(
          "The MAC address didn't change: the VM still reports \(config.macAddress ?? "no address").")
      }
    }

    if let spec = DisplaySpec(options.display) {
      if let display = config.display {
        if spec.width > 0, display.width != spec.width {
          problems.append("The display width is still \(display.width), not \(spec.width).")
        }
        if spec.height > 0, display.height != spec.height {
          problems.append("The display height is still \(display.height), not \(spec.height).")
        }
        if display.unit != spec.unit {
          problems.append(
            "The display unit is still \(Self.describeUnit(display.unit)), not \(Self.describeUnit(spec.unit)).")
        }
        if display.pixelsPerInch != spec.pixelsPerInch {
          problems.append(
            "The pixel density is still \(Self.describeDensity(display.pixelsPerInch)), "
              + "not \(Self.describeDensity(spec.pixelsPerInch)).")
        }
      } else {
        problems.append("The display settings couldn't be read back from the VM's configuration.")
      }
    }
    return problems
  }

  private static func describeUnit(_ unit: String?) -> String {
    switch unit {
    case "px": "pixels"
    case "pt": "points"
    default: "automatic"
    }
  }

  private static func describeDensity(_ pixelsPerInch: Int?) -> String {
    if let pixelsPerInch { "\(pixelsPerInch) pixels per inch" } else { "the default (72)" }
  }
}

/// A parsed `--display` argument: `WIDTHxHEIGHT[pt|px][@ppi]`, accepting exactly what Tart does.
struct DisplaySpec: Equatable {
  var width: Int
  var height: Int
  var unit: String?
  var pixelsPerInch: Int?

  init(width: Int, height: Int, unit: String?, pixelsPerInch: Int?) {
    self.width = width
    self.height = height
    self.unit = unit
    self.pixelsPerInch = pixelsPerInch
  }

  /// Mirrors Tart's `VMDisplayConfig.init(argument:)`; nil for empty input or a spec Tart rejects.
  init?(_ text: String?) {
    guard let argument = text, !argument.isEmpty else { return nil }
    var remainder = argument
    var unit: String? = nil
    var pixelsPerInch: Int? = nil

    if let separator = remainder.lastIndex(of: "@") {
      guard let value = Int(remainder[remainder.index(after: separator)...]), value > 0 else {
        return nil
      }
      pixelsPerInch = value
      remainder = String(remainder[..<separator])
    }
    if remainder.hasSuffix("px") {
      remainder = String(remainder.dropLast(2))
      unit = "px"
    } else if remainder.hasSuffix("pt") {
      remainder = String(remainder.dropLast(2))
      unit = "pt"
    }

    let parts = remainder.components(separatedBy: "x").map { Int($0) ?? 0 }
    if pixelsPerInch != nil, parts.count != 2 || parts.contains(where: { $0 <= 0 }) { return nil }
    self.width = parts.count > 0 ? parts[0] : 0
    self.height = parts.count > 1 ? parts[1] : 0
    self.unit = unit
    self.pixelsPerInch = pixelsPerInch
  }
}
