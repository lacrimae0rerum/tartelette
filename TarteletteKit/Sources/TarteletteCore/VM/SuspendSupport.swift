import Foundation
import Virtualization

/// Whether Tart can suspend and resume one VM, mirroring Tart's own validation.
///
/// Tart 2.42 added suspending and resuming Linux VMs (openai/tart#1297): a Linux VM needs a
/// machine identifier recorded in its `config.json` (`machineIdentifier`, the base64
/// `VZGenericMachineIdentifier.dataRepresentation`). Linux VMs created by older Tart don't have
/// one, and Tart refuses to suspend or resume them, so they stay rejected here too. macOS VMs
/// suspend with `--suspendable` on every Tart that offers the flag.
public enum SuspendSupport {
  /// What suspending a Linux VM needs from the Tart in use.
  public struct Requirements: Sendable, Hashable {
    /// Whether the Tart in use is a known release of 2.42 or later. An unreadable version (a
    /// `SNAPSHOT` build, or `tart --version` that hasn't answered) doesn't count: it must be
    /// provable, or Tart may be older than it looks.
    public var linuxSuspendSupported: Bool

    /// The requirements a Linux VM that Tartelette can suspend meets.
    public init(linuxSuspendSupported: Bool = true) {
      self.linuxSuspendSupported = linuxSuspendSupported
    }
  }

  /// Whether `machineIdentifier` — the base64 `VZGenericMachineIdentifier.dataRepresentation`
  /// from a Linux VM's `config.json` — decodes to an identifier this host accepts. The same check
  /// Tart makes before it runs a suspendable VM, so a corrupt or foreign identifier is rejected
  /// here instead of failing the launch.
  public static func hasValidLinuxMachineIdentifier(_ machineIdentifier: String?) -> Bool {
    guard let machineIdentifier, let data = Data(base64Encoded: machineIdentifier) else { return false }
    return VZGenericMachineIdentifier(dataRepresentation: data) != nil
  }

  /// The problems that stop Tart from suspending (or resuming) this VM, as user-facing messages.
  /// Empty when it can. macOS needs nothing beyond `--suspendable`; unknown VMs are always
  /// rejected, the way they were when only macOS VMs could be suspended.
  public static func suspendProblems(
    os: VMOperatingSystem, config: VMConfigFile?, requirements: Requirements = Requirements()
  ) -> [String] {
    switch os {
    case .macOS:
      return []
    case .linux:
      var problems: [String] = []
      if !requirements.linuxSuspendSupported {
        problems.append("Suspending Linux VMs needs Tart 2.42 or later. Update Tart in Settings.")
      }
      guard let config else {
        problems.append("Tartelette couldn't read this VM's configuration, so it can't be suspended.")
        return problems
      }
      if !hasValidLinuxMachineIdentifier(config.machineIdentifier) {
        problems.append(
          "This Linux VM has no usable machine identifier, which Tart needs to suspend and resume it. Linux VMs created before Tart 2.42 don't have one; clone the VM with a newer Tart to give it one."
        )
      }
      return problems
    case .unknown:
      return ["Tartelette can't tell which operating system this VM runs, so it can't be suspended."]
    }
  }

  /// The problems that stop Tart from resuming this suspended VM with these run options.
  ///
  /// Tart turns `--suspendable` back on for a suspended VM and then rejects the input devices it
  /// drops, so on top of everything `suspendProblems` checks, the options must keep the VM's
  /// keyboard, pointer and trackpad enabled.
  public static func resumeProblems(
    os: VMOperatingSystem, config: VMConfigFile?, options: RunOptions, requirements: Requirements = Requirements()
  ) -> [String] {
    var problems = suspendProblems(os: os, config: config, requirements: requirements)
    if options.noKeyboard || options.noPointer || options.noTrackpad {
      problems.append(
        "Resuming rebuilds the devices the VM was started with, so its keyboard, pointer and trackpad must stay enabled."
      )
    }
    return problems
  }
}
