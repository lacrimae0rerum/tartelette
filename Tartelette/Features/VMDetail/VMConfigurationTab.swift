import AppKit
import SwiftUI
import TarteletteInstall
import TarteletteKit

/// Edits a VM's hardware with `tart set`.
///
/// Carry the refit flags for old releases and the pixel density for Tart 2.43+.
struct VMConfigurationTab: View {
  let vm: VMListing
  @Environment(AppModel.self) private var model

  @State private var draft: ConfigurationDraft?
  @State private var baseline: ConfigurationDraft?
  @State private var isApplying = false
  @State private var errorMessage: String?
  @State private var confirmation: String?
  /// Identifies the banner on screen, so an older banner's timer never hides a newer one.
  @State private var confirmationToken = UUID()

  var body: some View {
    let current = ConfigurationDraft(config: model.library.config(of: vm.name), listing: vm)

    Group {
      if let current, let draft = Binding($draft) {
        editor(draft: draft, baseline: current)
      } else if current == nil {
        EmptyStateView(
          "Configuration Unavailable", systemImage: "exclamationmark.triangle",
          message: "Tartelette couldn't read this VM's config.json.")
      } else {
        ProgressView()
      }
    }
    .onAppear { adopt(current, force: true) }
    .onChange(of: current) { _, newValue in adopt(newValue, force: false) }
  }

  /// Takes a fresh baseline from disk, keeping unsaved edits unless `force` is set.
  private func adopt(_ newBaseline: ConfigurationDraft?, force: Bool) {
    guard let newBaseline else { return }
    if force || draft == nil || draft == baseline {
      draft = newBaseline
    }
    baseline = newBaseline
  }

  private func editor(draft: Binding<ConfigurationDraft>, baseline: ConfigurationDraft) -> some View {
    let config = model.library.config(of: vm.name)
    let os = model.library.os(of: vm.name)
    let keepsSavedRefit = Self.keepsSavedDisplayRefit(versionText: model.context.version)
    let supportsDensity = Self.supportsDisplayDensity(versionText: model.context.version)
    let options = draft.wrappedValue.setOptions(
      name: vm.name, baseline: baseline, tartSupportsDisplayDensity: supportsDensity)
    let caps = model.context.capabilities
    let supportsManualMAC = caps.isKnown && caps.supports("set", option: "--mac")
    var problems = draft.wrappedValue.problems(config: config, tartSupportsDisplayDensity: supportsDensity)
    if options.macAddress != nil && !supportsManualMAC {
      problems.append("The selected Tart must support --mac to apply this address.")
    }
    let isLocked = vm.state != .stopped
    let hasChanges = draft.wrappedValue != baseline

    let requested = draft.wrappedValue
    if requested.refit == .automatic, baseline.refit.value != nil, keepsSavedRefit {
      problems.append("This version of Tart cannot restore Automatic. Choose Resize with window or Keep fixed size.")
    }
    if options.display != nil, !supportsDensity, baseline.pixelsPerInch != nil || requested.pixelsPerInch != nil {
      problems.append("Tart 2.43 or later is required to edit this display without losing its density.")
    }

    return Form {
      if isLocked {
        Section {
          InlineNotice(
            .warning,
            vm.state == .suspended
              ? "Resume and shut down “\(vm.name)” before changing its hardware. Stopping a suspended VM discards its saved state."
              : "Shut down “\(vm.name)” to change its hardware.")
        }
      }

      ProcessorMemorySection(draft: draft, config: config)
        .disabled(isLocked)
      DisplaySection(draft: draft, os: os, supportsDensity: supportsDensity)
        .disabled(isLocked)
      DiskSection(draft: draft, baseline: baseline, format: config?.diskFormat)
        .disabled(isLocked)
      IdentitySection(
        draft: draft, os: os, currentMAC: config?.macAddress, supportsManualMAC: supportsManualMAC)
        .disabled(isLocked)
      VMAgentAccessSection(vmName: vm.name)

      if !problems.isEmpty {
        Section {
          ForEach(problems, id: \.self) { problem in
            InlineNotice(.error, problem)
          }
        }
      }
    }
    .formStyle(.grouped)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      VStack(spacing: 10) {
        if hasChanges && problems.isEmpty {
          CommandPreview(commandLine: TartCommand.set(options).commandLine)
        }
        if let errorMessage {
          InlineNotice(.error, errorMessage)
        }
        HStack {
          if let confirmation {
            Label(confirmation, systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
              .font(.callout)
              .transition(.opacity)
          }
          Spacer()
          if isApplying { ProgressView().controlSize(.small) }
          Button("Revert") {
            self.draft = baseline
            errorMessage = nil
          }
          .disabled(!hasChanges || isApplying)
          Button("Apply") { apply(options) }
            .keyboardShortcut("s", modifiers: .command)
            .buttonStyle(.borderedProminent)
            .disabled(!hasChanges || !problems.isEmpty || isLocked || isApplying)
        }
      }
      .padding(16)
      .background(.bar)
    }
  }

  private func apply(_ options: SetOptions) {
    isApplying = true
    errorMessage = nil
    let name = vm.name
    let requestedRefit = draft?.refit
    let client = model.context.client
    Task {
      do {
        // Verify by re-reading config.json that Tart actually saved what was asked
        // (the MAC address, and the display with or without a @ppi density).
        try await model.library.applySettings(options)
      } catch {
        isApplying = false
        errorMessage = error.localizedDescription
        return
      }
      // Take the new baseline only after the library has re-read both config.json and the listing
      // (disk capacity), so the draft never starts from stale values.
      await model.library.refreshAndWait()
      isApplying = false
      guard client === model.context.client, model.library.lastError == nil,
        let listing = model.library.vm(named: name),
        let fresh = ConfigurationDraft(config: model.library.config(of: name), listing: listing)
      else {
        errorMessage = "Could not verify the saved configuration. Refresh the VM before editing again."
        return
      }
      adopt(fresh, force: true)
      guard fresh.refit == requestedRefit else {
        errorMessage = "Tart kept a different window-resizing setting. The current value is shown."
        return
      }
      showConfirmation("Saved. Changes take effect the next time the VM starts.")
    }
  }

  private func showConfirmation(_ message: String) {
    let token = UUID()
    confirmationToken = token
    withAnimation { confirmation = message }
    Task {
      try? await Task.sleep(for: .seconds(4))
      if confirmationToken == token { withAnimation { confirmation = nil } }
    }
  }

  // MARK: Installed Tart

  /// Whether `tart set` keeps the saved window-resizing preference when both refit flags are
  /// omitted (Tart 2.41.0 and later). `SNAPSHOT` and unparseable versions are treated as the
  /// newest behaviour, matching how unknown capabilities permit everything.
  static func keepsSavedDisplayRefit(versionText: String?) -> Bool {
    guard let version = versionText.flatMap(TartVersion.init) else { return true }
    return version >= TartVersion(major: 2, minor: 41)
  }

  /// Whether `tart set --display` understands the `@ppi` density suffix (verified against
  /// 2.43.0). Older versions can silently misread an unsupported suffix.
  static func supportsDisplayDensity(versionText: String?) -> Bool {
    guard let version = versionText.flatMap(TartVersion.init) else { return false }
    return version >= TartVersion(major: 2, minor: 43)
  }
}

// MARK: - Draft

/// The editable subset of `config.json`, compared with the saved values to build `tart set`.
struct ConfigurationDraft: Equatable {
  enum DisplayUnit: String, CaseIterable, Identifiable {
    case automatic = "", points = "pt", pixels = "px"
    var id: String { rawValue }

    var title: String {
      switch self {
      case .automatic: "Automatic"
      case .points: "Points"
      case .pixels: "Pixels"
      }
    }
  }

  enum Refit: String, CaseIterable, Identifiable {
    case automatic, on, off
    var id: String { rawValue }

    init(_ value: Bool?) {
      self =
        switch value {
        case true?: .on
        case false?: .off
        case nil: .automatic
        }
    }

    var value: Bool? {
      switch self {
      case .automatic: nil
      case .on: true
      case .off: false
      }
    }
  }

  /// Display pixel density presets that mirror common Retina scales. Tart treats 72 as the
  /// default, so it is offered as a plain number rather than a named scale.
  static let densityPresets: [(title: String, ppi: Int)] = [
    ("Default (72)", 72), ("1.5× (108)", 108), ("2× (144)", 144), ("2.5× (180)", 180), ("3× (216)", 216),
  ]

  var cpuCount: Int
  var memoryMB: UInt64
  /// The guest's OS: the `@ppi` density suffix is a macOS-guest concept.
  let os: VMOperatingSystem
  var width: Int
  var height: Int
  var unit: DisplayUnit
  /// HiDPI pixel density from `display.pixelsPerInch`, carried into `--display` so `tart set`,
  /// which replaces the whole display field, doesn't drop it.
  var pixelsPerInch: Int?
  var refit: Refit
  var diskSizeGB: Int
  /// False when Tart couldn't report the disk's capacity (e.g. an ASIF disk held by a running VM);
  /// the size can't be changed then, because growing needs a known starting point.
  var isDiskCapacityKnown: Bool
  var replacementDiskPath: String?
  /// A manually entered MAC address, as typed (validated on use). Only editable when the
  /// installed Tart accepts `--mac` (Tart 2.41+).
  var macAddress: String?
  var randomMAC = false
  var randomSerial = false

  init?(config: VMConfigFile?, listing: VMListing) {
    guard let config else { return nil }
    cpuCount = config.cpuCount
    memoryMB = config.memorySize / 1024 / 1024
    os = config.operatingSystem
    width = config.display?.width ?? 1024
    height = config.display?.height ?? 768
    unit = DisplayUnit(rawValue: config.display?.unit ?? "") ?? .automatic
    pixelsPerInch = config.display?.pixelsPerInch
    refit = Refit(config.displayRefit)
    if let capacity = listing.diskGB, capacity.isFinite, capacity >= 0, capacity < 1_000_000 {
      diskSizeGB = Int(capacity)
      isDiskCapacityKnown = true
    } else {
      diskSizeGB = 0
      isDiskCapacityKnown = false
    }
  }

  /// The `--display` value. `tart set` replaces the whole display field, so a macOS pixel edit
  /// carries the saved density over as `@ppi` — but only when the installed Tart parses the suffix.
  func displayArgument(supportsDensity: Bool) -> String {
    let base = "\(width)x\(height)\(unit.rawValue)"
    guard supportsDensity, os == .macOS, unit == .pixels, let pixelsPerInch, pixelsPerInch > 0 else {
      return base
    }
    return "\(base)@\(pixelsPerInch)"
  }

  /// Only changed fields go into `tart set`, except display refit, which Tart would otherwise reset.
  /// `tartSupportsDisplayDensity` says whether the installed Tart parses `--display …@ppi`; when it
  /// doesn't, the density is left out rather than sent as syntax the executable may reject.
  func setOptions(name: String, baseline: ConfigurationDraft, tartSupportsDisplayDensity: Bool) -> SetOptions {
    let displayChanged = width != baseline.width || height != baseline.height || unit != baseline.unit
      || pixelsPerInch != baseline.pixelsPerInch
    return SetOptions(
      name: name,
      cpuCount: cpuCount != baseline.cpuCount ? cpuCount : nil,
      memoryMB: memoryMB != baseline.memoryMB ? memoryMB : nil,
      display: displayChanged ? displayArgument(supportsDensity: tartSupportsDisplayDensity) : nil,
      displayRefit: refit.value,
      macAddress: macAddress.flatMap(MACAddressValidation.normalizedUnicast),
      randomMAC: randomMAC,
      randomSerial: randomSerial,
      diskPath: replacementDiskPath,
      diskSizeGB: baseline.isDiskCapacityKnown && diskSizeGB > baseline.diskSizeGB ? diskSizeGB : nil
    )
  }

  func problems(config: VMConfigFile?, tartSupportsDisplayDensity: Bool) -> [String] {
    var problems: [String] = []
    let minimumCPU = max(1, config?.cpuCountMin ?? 1)
    if cpuCount < minimumCPU { problems.append("This VM needs at least \(minimumCPU) CPUs.") }
    if let minimum = config?.memorySizeMin, memoryMB * 1024 * 1024 < minimum {
      problems.append("This VM needs at least \(Formatting.memory(minimum)) of memory.")
    }
    if width < 320 || height < 240 { problems.append("The display must be at least 320 × 240.") }
    if let path = replacementDiskPath, !FileManager.default.fileExists(atPath: path) {
      problems.append("The replacement disk image no longer exists.")
    }
    if let problem = MACAddressValidation.problem(with: macAddress ?? "") {
      problems.append(problem)
    }
    if macAddress != nil && randomMAC {
      problems.append("Choose one: a specific MAC address or a new random one.")
    }
    if os != .macOS, pixelsPerInch != nil {
      problems.append("Pixel density needs a macOS VM with a resolution in pixels.")
    } else if tartSupportsDisplayDensity, let pixelsPerInch, pixelsPerInch <= 0 {
      problems.append("Pixel density must be a positive number of pixels per inch.")
    }
    return problems
  }
}

// MARK: - Sections

private struct ProcessorMemorySection: View {
  @Binding var draft: ConfigurationDraft
  let config: VMConfigFile?

  private var hostCores: Int { ProcessInfo.processInfo.activeProcessorCount }
  private var hostMemoryMB: UInt64 { ProcessInfo.processInfo.physicalMemory / 1024 / 1024 }

  var body: some View {
    let minimumCPU = max(1, config?.cpuCountMin ?? 1)
    let minimumMB = max(512, (config?.memorySizeMin ?? 0) / 1024 / 1024)
    let maximumMB = max(minimumMB, hostMemoryMB)

    Section {
      LabeledContent {
        HStack(spacing: 8) {
          Text("\(draft.cpuCount)")
            .monospacedDigit()
            .frame(minWidth: 24, alignment: .trailing)
          Stepper("Processors", value: $draft.cpuCount, in: minimumCPU...max(minimumCPU, hostCores))
            .labelsHidden()
        }
      } label: {
        Text("Processors")
        Text("This Mac has \(hostCores) cores.")
      }

      LabeledContent {
        HStack(spacing: 10) {
          Slider(
            value: Binding(
              get: { Double(draft.memoryMB) },
              set: { draft.memoryMB = UInt64(($0 / 512).rounded() * 512) }),
            in: Double(minimumMB)...Double(maximumMB)
          )
          .frame(minWidth: 160)
          Text(Formatting.megabytes(draft.memoryMB))
            .monospacedDigit()
            .frame(minWidth: 56, alignment: .trailing)
          Stepper(
            "Memory", value: $draft.memoryMB, in: minimumMB...maximumMB, step: 512
          )
          .labelsHidden()
        }
      } label: {
        Text("Memory")
        Text(memoryCaption(minimumMB: minimumMB))
      }
    } header: {
      Text("Processor & Memory")
    }
  }

  private func memoryCaption(minimumMB: UInt64) -> String {
    let host = Formatting.memory(ProcessInfo.processInfo.physicalMemory)
    if draft.memoryMB * 4 > hostMemoryMB * 3 {
      return "Leaving little memory for macOS (\(host) installed) can slow everything down."
    }
    return "Minimum \(Formatting.megabytes(minimumMB)) · this Mac has \(host)."
  }
}

private struct DisplaySection: View {
  @Binding var draft: ConfigurationDraft
  let os: VMOperatingSystem
  let supportsDensity: Bool

  private static let presets: [(String, Int, Int)] = [
    ("1024 × 768", 1024, 768), ("1280 × 800", 1280, 800), ("1440 × 900", 1440, 900),
    ("1680 × 1050", 1680, 1050), ("1920 × 1080", 1920, 1080), ("1920 × 1200", 1920, 1200),
    ("2560 × 1440", 2560, 1440), ("3840 × 2160", 3840, 2160),
  ]

  /// Density is editable only where Tart accepts it: a macOS guest, a pixel resolution and
  /// Tart 2.43+. Editing the resolution or switching the unit away from pixels clears it,
  /// mirroring Tart's own `--display` semantics.
  private var isDensityEditable: Bool { supportsDensity && os == .macOS && draft.unit == .pixels }

  var body: some View {
    Section {
      LabeledContent("Resolution") {
        HStack(spacing: 6) {
          TextField("Width", value: $draft.width, format: .number.grouping(.never))
            .labelsHidden()
            .frame(width: 72)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Width")
          Text("×").foregroundStyle(.secondary)
          TextField("Height", value: $draft.height, format: .number.grouping(.never))
            .labelsHidden()
            .frame(width: 72)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Height")
          Menu {
            ForEach(Self.presets, id: \.0) { preset in
              Button(preset.0) {
                draft.width = preset.1
                draft.height = preset.2
              }
            }
          } label: {
            Image(systemName: "rectangle.3.group")
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help("Common resolutions")
        }
        .textFieldStyle(.roundedBorder)
      }

      Picker(selection: $draft.unit) {
        ForEach(ConfigurationDraft.DisplayUnit.allCases) { unit in
          Text(unit.title).tag(unit)
        }
      } label: {
        Text("Units")
        Text(
          os == .linux
            ? "Linux guests always use pixels."
            : "Points size the display for this Mac's screen (Retina-sharp); pixels are exact.")
      }

      if draft.unit != .pixels, draft.pixelsPerInch != nil {
        InlineNotice(.warning, "Saving a non-pixel resolution clears the custom pixel density.")
      }
      if isDensityEditable {
        LabeledContent {
          HStack(spacing: 8) {
            Button("Reset") { draft.pixelsPerInch = nil }.disabled(draft.pixelsPerInch == nil)
            Menu {
              ForEach(ConfigurationDraft.densityPresets, id: \.ppi) { preset in
                Button(preset.title) { draft.pixelsPerInch = preset.ppi }
              }
            } label: {
              Image(systemName: "chart.bar.doc.horizontal")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Common densities")
            TextField(
              "Density", value: Binding(
                get: { draft.pixelsPerInch },
                set: { draft.pixelsPerInch = $0 }),
              format: .number.grouping(.never)
            )
            .labelsHidden()
            .frame(width: 72)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel("Pixel density")
          }
          .textFieldStyle(.roundedBorder)
        } label: {
          Text("Pixel density")
          Text("Pixels per inch for this pixel resolution (Tart 2.43 or newer).")
        }
      }

      Picker(selection: $draft.refit) {
        Text("Automatic").tag(ConfigurationDraft.Refit.automatic)
        Text("Resize with window").tag(ConfigurationDraft.Refit.on)
        Text("Keep fixed size").tag(ConfigurationDraft.Refit.off)
      } label: {
        Text("Window resizing")
        Text("Automatic resizes macOS guests and keeps Linux guests fixed.")
      }

    } header: {
      Text("Display")
    }
  }
}

private struct DiskSection: View {
  @Binding var draft: ConfigurationDraft
  let baseline: ConfigurationDraft
  let format: String?

  var body: some View {
    Section {
      if baseline.isDiskCapacityKnown {
        LabeledContent {
          HStack(spacing: 8) {
            Text("\(draft.diskSizeGB) GB").monospacedDigit()
            Stepper(
              "Disk size", value: $draft.diskSizeGB, in: baseline.diskSizeGB...max(baseline.diskSizeGB, 4_000), step: 10
            )
            .labelsHidden()
          }
        } label: {
          Text("Disk size")
          Text(
            draft.diskSizeGB > baseline.diskSizeGB
              ? "The guest must grow its partition afterwards (the guest agent does this on Cirrus Labs images)."
              : "Disks can only grow. They take space on this Mac only as the guest writes.")
        }
      } else {
        LabeledContent {
          Text("Unknown").foregroundStyle(.secondary)
        } label: {
          Text("Disk size")
          Text("Tart couldn't report this disk's capacity right now, so it can't be resized. Stop the VM and try again.")
        }
      }

      LabeledContent {
        HStack {
          if let path = draft.replacementDiskPath {
            Text((path as NSString).abbreviatingWithTildeInPath)
              .lineLimit(1)
              .truncationMode(.middle)
            Button {
              draft.replacementDiskPath = nil
            } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Keep the current disk")
          }
          Button("Choose…") { chooseDisk() }
        }
      } label: {
        Text("Replace contents")
        Text(
          draft.replacementDiskPath == nil
            ? "Copy a raw disk image over this VM's disk."
            : "Everything on the current disk will be overwritten.")
      }
    } header: {
      HStack {
        Text("Storage")
        Spacer()
        if let format {
          Text(format.uppercased()).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  private func chooseDisk() {
    let panel = NSOpenPanel()
    panel.title = "Choose a Disk Image"
    panel.message = "Its contents replace the VM's disk."
    panel.prompt = "Choose"
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
      draft.replacementDiskPath = url.path
    }
  }
}

private struct IdentitySection: View {
  @Binding var draft: ConfigurationDraft
  let os: VMOperatingSystem
  let currentMAC: String?
  let supportsManualMAC: Bool

  var body: some View {
    Section {
      if supportsManualMAC {
        LabeledContent {
          TextField(
            "MAC address",
            text: Binding(
              get: { draft.macAddress ?? "" },
              set: { draft.macAddress = $0.isEmpty ? nil : $0 }))
            .labelsHidden()
            .frame(maxWidth: 220)
            .multilineTextAlignment(.trailing)
            .textFieldStyle(.roundedBorder)
            .fontDesign(.monospaced)
            .help("Six pairs of hexadecimal digits, colon-separated (for example 6e:ea:20:d0:59:75).")
        } label: {
          Text("MAC address")
          Text(
            currentMAC.map { current in
              "Currently \(current). A unicast address you type here replaces it."
            } ?? "Set the VM's network identity to a specific unicast address.")
        }
      }
      Toggle(isOn: $draft.randomMAC) {
        Text("Generate a new MAC address")
        Text("Gives the VM a new network identity and, usually, a new IP address.")
      }
      if os == .macOS {
        Toggle(isOn: $draft.randomSerial) {
          Text("Generate a new serial number")
          Text("Makes macOS treat the VM as a different Mac (for example, for Apple Account sign-in).")
        }
      }
    } header: {
      Text("Identity")
    }
  }
}
