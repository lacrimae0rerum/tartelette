import AppKit
import Observation
import SwiftUI
import TarteletteKit

// MARK: - Form state

/// The New VM › Template tab's input: which recipe to run, the VM's name and where the new
/// private key must be written. The key destination has no default — it is only ever the file
/// the user picked, so a private key never lands somewhere Tartelette chose on its own.
struct TemplateForm {
  /// The recipe that will run — selected explicitly; the standard New VM tabs don't use it.
  var selection: LinuxTemplate = .docker
  var name = ""
  var nameEdited = false
  /// Where `ssh-keygen` writes the private key, or nil until the user chooses one.
  var keyDestination: URL?
}

// MARK: - SSH key

/// The key pair the template flow authorizes in the guest.
///
/// Only the public key is sent to the guest (as the recipe's `authorizedKey`); the private key
/// is generated in a private staging directory beside the chosen file and published without replacement.
nonisolated enum TemplateSSHKey {
  enum KeyError: Error, LocalizedError {
    /// `ssh-keygen` refuses to overwrite; so does the flow, before anything is touched.
    case destinationExists(String)
    case sshKeygenFailed(String)
    case unreadablePublicKey(String)

    var errorDescription: String? {
      switch self {
      case .destinationExists(let path): "“\(path)” already exists — choose another name for the key."
      case .sshKeygenFailed(let detail):
        detail.isEmpty ? "ssh-keygen couldn't create the key pair." : "ssh-keygen couldn't create the key pair:\n\(detail)"
      case .unreadablePublicKey(let detail): "The key pair was created, but its public key couldn't be read: \(detail)"
      }
    }
  }

  /// Generates an ed25519 pair at `destination` (private) and `destination.pub` (public) and
  /// returns the public key line that the recipe authorizes in the guest.
  static func generate(at destination: URL, comment: String) throws -> String {
    let manager = FileManager.default
    let publicKeyURL = destination.appendingPathExtension("pub")
    var info = stat()
    if lstat(destination.path, &info) == 0 || lstat(publicKeyURL.path, &info) == 0 {
      throw KeyError.destinationExists((destination.path as NSString).abbreviatingWithTildeInPath)
    }

    let stage = destination.deletingLastPathComponent().appendingPathComponent(".tartelette-" + UUID().uuidString)
    do {
      try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch { throw KeyError.sshKeygenFailed(error.localizedDescription) }
    defer { try? manager.removeItem(at: stage) }
    let key = stage.appendingPathComponent("key")
    let stagedPublicKey = key.appendingPathExtension("pub")
    let process = Process()
    process.standardInput = FileHandle.nullDevice
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-t", "ed25519", "-N", "", "-C", comment, "-f", key.path]
    let standardError = Pipe()
    process.standardOutput = FileHandle.nullDevice
    process.standardError = standardError
    do {
      try process.run()
    } catch {
      throw KeyError.sshKeygenFailed(error.localizedDescription)
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      let detail = String(
        decoding: standardError.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
      ).trimmingCharacters(in: .whitespacesAndNewlines)
      throw KeyError.sshKeygenFailed(detail)
    }

    guard let publicKey = try? String(contentsOf: stagedPublicKey, encoding: .utf8) else {
      throw KeyError.unreadablePublicKey("no public key was written at \(publicKeyURL.path)")
    }
    let line = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard line.hasPrefix("ssh-"), !line.contains(where: \.isNewline) else {
      throw KeyError.unreadablePublicKey("it doesn't look like one OpenSSH public key line.")
    }
    // link(2) refuses to replace even a dangling symlink. Publish the private key last.
    do {
      try manager.linkItem(at: stagedPublicKey, to: publicKeyURL)
      try manager.linkItem(at: key, to: destination)
    } catch { throw KeyError.sshKeygenFailed(error.localizedDescription) }
    return line
  }
}

// MARK: - Creation flow

/// Only the clone made in this sheet may be provisioned again.
struct TemplateClone: Equatable {
  let directory: URL
  let fingerprint: String
  let template: LinuxTemplate

  init?(_ template: LinuxTemplate, name: String, paths: TartPaths) {
    guard VMNameValidation.problem(with: name) == nil,
      let identity = VMFingerprint.of(vmNamed: name, paths: paths)
    else { return nil }
    self.template = template
    directory = paths.vmDirectory(name)
    fingerprint = identity
  }
}

@MainActor @Observable
final class TemplateCreation {
  private(set) var isWorking = false
  private(set) var stopUnconfirmed = false
  private(set) var phase: TemplateProvisioner.Phase?
  private(set) var progress: Double?
  private(set) var lastLine: String?
  private(set) var failureMessage: String?
  private var clone: TemplateClone?
  private var savedKey: (destination: URL, vm: URL, template: LinuxTemplate, line: String)?
  private var task: Task<Void, Never>?
  private var attempt = UUID()

  func canRetry(_ template: LinuxTemplate, name: String, paths: TartPaths) -> Bool {
    guard let clone else { return false }
    return clone == TemplateClone(template, name: name, paths: paths)
  }

  func start(
    template: LinuxTemplate,
    name: String,
    keyDestination: URL,
    client: TartClient,
    logDirectory: URL,
    completion: @escaping @MainActor (String) -> Void
  ) {
    guard !stopUnconfirmed, !isWorking, VMNameValidation.problem(with: name) == nil else { return }
    let paths = client.environment.paths
    let retry = canRetry(template, name: name, paths: paths)
    guard retry || !FileManager.default.fileExists(atPath: paths.vmDirectory(name).path) else {
      failureMessage = "A VM already exists at that location. Choose another name."
      return
    }
    attempt = UUID()
    let id = attempt
    failureMessage = nil
    phase = nil
    progress = nil
    lastLine = nil
    let provisioner = TemplateProvisioner(client: client, logDirectory: logDirectory)
    isWorking = true
    task = Task { [self] in
      defer { task = nil }
      do {
        let key: String
        let directory = paths.vmDirectory(name)
        if let savedKey, savedKey.destination == keyDestination, savedKey.vm == directory, savedKey.template == template {
          let pub = keyDestination.appendingPathExtension("pub")
          guard try [keyDestination, pub].allSatisfy({
            let attrs = try FileManager.default.attributesOfItem(atPath: $0.path)
            return attrs[.type] as? FileAttributeType == .typeRegular
          }), try String(contentsOf: pub, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == savedKey.line
          else { throw TemplateSSHKey.KeyError.unreadablePublicKey("The saved key pair changed.") }
          key = savedKey.line
        } else {
          key = try await generateKey(at: keyDestination, comment: "tartelette/\(name)")
          savedKey = (keyDestination, directory, template, key)
        }
        try Task.checkCancellation()
        // Provisioner events come from background tasks; hop to the main actor to apply them.
        let events: @Sendable (TemplateProvisioner.Event) -> Void = { [weak self] event in
          Task { @MainActor [weak self] in
            guard let self, self.isWorking, self.attempt == id else { return }
            self.apply(event)
          }
        }
        if !retry {
          try await provisioner.cloneBase(named: name, events: events)
          clone = TemplateClone(template, name: name, paths: paths)
        }
        try Task.checkCancellation()
        guard canRetry(template, name: name, paths: paths) else {
          failureMessage = "The cloned VM has changed or disappeared. Setup stopped."
          isWorking = false
          return
        }
        _ = try await provisioner.provision(template, vm: name, authorizedKey: key, includeKubeconfig: false, events: events)
        try Task.checkCancellation()
        // The guest is ready. The kubeconfig, when there is one, answers inside the guest only.
        completion(name)
      } catch let error as TemplateProvisionError where error == .localStopUnconfirmed {
        stopUnconfirmed = true
        failureMessage = error.localizedDescription
      } catch TemplateProvisionError.recipeTimedOut(let vm, let seconds, .stillRunning) {
        stopUnconfirmed = true
        failureMessage = TemplateProvisionError.recipeTimedOut(vm: vm, seconds: seconds, localStop: .stillRunning).localizedDescription
      } catch where Task.isCancelled {
        failureMessage = "Setup cancelled. Any VM and keys are kept. Check the guest before retrying as its recipe may still be running."
      } catch {
        failureMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      }
      isWorking = false
    }
  }

  /// Stops the running step; the cloned VM (if any) is kept.
  func cancel() {
    task?.cancel()
  }

  /// Applies provisioner events on the main actor.
  private func apply(_ event: TemplateProvisioner.Event) {
    switch event {
    case .phase(let value):
      phase = value
    case .progress(let value):
      progress = value
    case .line(let text, _):
      lastLine = text
    }
  }

  /// `ssh-keygen` runs off the main actor (it's a short blocking call).
  private func generateKey(at destination: URL, comment: String) async throws -> String {
    try await Task.detached(priority: .userInitiated) {
      try TemplateSSHKey.generate(at: destination, comment: comment)
    }.value
  }
}

// MARK: - Tab

/// The Template tab: explicit recipe selection, VM name, an explicitly chosen private-key
/// destination, and the limits of what the set-up exposes. The standard tabs are untouched.
struct TemplateTab: View {
  @Binding var form: TemplateForm
  let flow: TemplateCreation
  @Environment(AppModel.self) private var model

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      SheetForm {
        SheetFormRow("Template") {
          Picker("Template", selection: $form.selection) {
            Text("Docker").tag(LinuxTemplate.docker)
            Text("k3s").tag(LinuxTemplate.k3s)
          }
          .pickerStyle(.radioGroup)
          .labelsHidden()
          FieldHint(recipeDescription)
        }
        SheetFormRow("Name") {
          TextField("VM name", text: nameBinding)
            .textFieldStyle(.roundedBorder)
          if flow.canRetry(form.selection, name: form.name, paths: model.context.paths) {
            FieldHint("Retry continues on the VM created by this sheet.")
          } else if let problem = model.library.problemWithNewName(form.name) {
            ValidationText(message: problem)
          }
        }
        SheetFormRow("Private key") {
          PathPickerField(
            path: form.keyDestination?.path,
            placeholder: "Choose where to save the key",
            choose: chooseKeyDestination
          )
          FieldHint(
            "Save the new Ed25519 key without a passphrase in a private local folder. Only its public key goes to the guest.")
        }
      }
      .disabled(flow.isWorking)

      SheetNote(.info, limitsNote)

      if flow.isWorking {
        progressSection
      }
    }
    .onChange(of: form.selection) {
      guard !form.nameEdited else { return }
      form.name = model.library.uniqueName(basedOn: form.selection.rawValue)
    }
  }

  // MARK: Parts

  private var recipeDescription: String {
    switch form.selection {
    case .docker: "Docker Engine with Buildx and Compose, ready to use from the VM's console."
    case .k3s: "A single-node Kubernetes cluster (k3s), with its admin kubeconfig in the guest."
    }
  }

  /// The limits of the flow, spelled out: the guest works on its own, and this Mac gets nothing.
  private var limitsNote: String {
    let base = """
      The Ubuntu image is cloned and the recipe runs inside the VM, so the guest needs internet. \
      Everything the template provides — the Docker socket and the k3s API at 127.0.0.1:6443 — \
      answers inside the guest: no port, service or key is exposed on this Mac. Open the VM's \
      Console, or SSH into it with the key you chose, to use it.
      """
    return form.selection == .k3s
      ? base + " The kubeconfig names the guest's own 127.0.0.1, so kubectl works from inside the VM."
      : base
  }

  private var progressSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(phaseTitle).font(.callout.weight(.medium))
        Spacer()
        Button("Stop Setup") { flow.cancel() }
      }
      if flow.phase == .cloning, let progress = flow.progress {
        ProgressView(value: progress)
      } else {
        ProgressView().controlSize(.small)
      }
      if let line = flow.lastLine {
        Text(line)
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.head)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }

  private var phaseTitle: String {
    switch flow.phase {
    case .cloning: "Cloning the Ubuntu image…"
    case .starting: "Starting the VM…"
    case .waitingForGuestAgent: "Waiting for the guest agent…"
    case .provisioning: "Running the \(form.selection.displayName) recipe…"
    case .readingKubeconfig: "Reading the kubeconfig…"
    case nil: "Preparing…"
    }
  }

  // MARK: Actions

  /// The private key's destination is chosen explicitly, with a save panel — never defaulted.
  private func chooseKeyDestination() {
    let suggestedName = form.name.isEmpty ? "tartelette-template" : "tartelette-\(form.name)"
    if let url = FilePanels.saveFile(
      title: "Save the Private Key",
      suggestedName: suggestedName,
      contentTypes: [],
      directoryURL: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    ) {
      form.keyDestination = url
    }
  }

  private var nameBinding: Binding<String> {
    Binding(
      get: { form.name },
      set: {
        form.name = $0
        form.nameEdited = true
      })
  }
}
