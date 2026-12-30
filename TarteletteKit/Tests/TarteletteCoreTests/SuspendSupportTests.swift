import Foundation
import Testing
import Virtualization

@testable import TarteletteCore

@Suite("Suspend and resume support")
struct SuspendSupportTests {
  /// A Linux `config.json` decoded the way Tartelette reads every VM's configuration.
  private func linuxConfig(machineIdentifier: String?) throws -> VMConfigFile {
    var object: [String: Any] = ["os": "linux", "cpuCount": 2, "memorySize": 4_294_967_296]
    if let machineIdentifier { object["machineIdentifier"] = machineIdentifier }
    return try TartOutputParsing.parseConfig(JSONSerialization.data(withJSONObject: object))
  }

  /// A fresh machine identifier, the way Tart creates one for a Linux VM.
  private var identifier: String { VZGenericMachineIdentifier().dataRepresentation.base64EncodedString() }

  @Test func macOSNeedsNothingBeyondTheFlag() {
    #expect(SuspendSupport.suspendProblems(os: .macOS, config: nil).isEmpty)
    #expect(
      SuspendSupport.resumeProblems(
        os: .macOS, config: nil, options: RunOptions(name: "vm"),
        requirements: SuspendSupport.Requirements(linuxSuspendSupported: false)
      ).isEmpty)
  }

  @Test func linuxNeedsTartAndAMachineIdentifier() throws {
    #expect(SuspendSupport.suspendProblems(os: .linux, config: try linuxConfig(machineIdentifier: identifier)).isEmpty)

    let oldTart = SuspendSupport.suspendProblems(
      os: .linux, config: try linuxConfig(machineIdentifier: identifier),
      requirements: SuspendSupport.Requirements(linuxSuspendSupported: false))
    #expect(oldTart == ["Suspending Linux VMs needs Tart 2.42 or later. Update Tart in Settings."])

    let oldVM = SuspendSupport.suspendProblems(os: .linux, config: try linuxConfig(machineIdentifier: nil))
    #expect(oldVM.count == 1 && oldVM[0].contains("machine identifier"))

    let unreadable = SuspendSupport.suspendProblems(os: .linux, config: nil)
    #expect(unreadable.count == 1 && unreadable[0].contains("couldn't read"))
  }

  @Test func rejectsUnknownVMs() {
    #expect(!SuspendSupport.suspendProblems(os: .unknown, config: nil).isEmpty)
    #expect(!SuspendSupport.resumeProblems(os: .unknown, config: nil, options: RunOptions(name: "vm")).isEmpty)
  }

  @Test func validatesTheIdentifierTheWayTartDecodesIt() {
    #expect(SuspendSupport.hasValidLinuxMachineIdentifier(identifier))
    #expect(!SuspendSupport.hasValidLinuxMachineIdentifier(nil))
    #expect(!SuspendSupport.hasValidLinuxMachineIdentifier("not base64!"))
    #expect(!SuspendSupport.hasValidLinuxMachineIdentifier(Data([1, 2, 3]).base64EncodedString()))
    #expect(!SuspendSupport.hasValidLinuxMachineIdentifier(""))
  }

  @Test func resumeKeepsTheInputDevicesTartRejects() throws {
    let config = try linuxConfig(machineIdentifier: identifier)
    #expect(SuspendSupport.resumeProblems(os: .linux, config: config, options: RunOptions(name: "vm")).isEmpty)

    for configure: (inout RunOptions) -> Void in [
      { $0.noKeyboard = true }, { $0.noPointer = true }, { $0.noTrackpad = true },
    ] {
      var options = RunOptions(name: "vm")
      configure(&options)
      #expect(!SuspendSupport.resumeProblems(os: .linux, config: config, options: options).isEmpty)
    }
  }

  @Test func configDecodesTheMachineIdentifier() throws {
    // One identifier, captured: `identifier` makes a fresh one on every access.
    let machineIdentifier = identifier
    #expect(try linuxConfig(machineIdentifier: nil).machineIdentifier == nil)
    #expect(try linuxConfig(machineIdentifier: machineIdentifier).machineIdentifier == machineIdentifier)
  }
}
