import Darwin
import Foundation

/// Opt-in support for Tart's `--vsock-socket` (Tart 2.43+): every guest vsock port is exposed
/// as a Unix socket named `vsock-<port>.sock` inside the VM's directory. Tart creates and owns
/// the socket; Tartelette only validates the ports and the directory, and never creates,
/// moves or removes anything on those paths.
public enum VsockSockets {
  /// `sockaddr_un.sun_path` holds 104 bytes including the terminating NUL, so a path longer
  /// than this can't be addressed by a client connecting to the socket Tart binds.
  public static let maximumSocketPathLength = 103

  /// The socket file Tart binds inside the VM's directory for `port`.
  public static func socketName(for port: UInt32) -> String { "vsock-\(port).sock" }

  /// The full path Tart will bind, e.g. `~/.tart/vms/dev/vsock-4000.sock`.
  public static func socketPath(in vmDirectory: URL, for port: UInt32) -> String {
    vmDirectory.appendingPathComponent(socketName(for: port)).path
  }

  /// Port numbers Tart refuses, as user-facing problems. Mirrors `tart run`'s own
  /// `--vsock-socket` validation so Tartelette rejects them before spawning Tart.
  /// Identical messages are reported once.
  public static func portProblems(for ports: [UInt32]) -> [String] {
    var problems: [String] = []
    var seen = Set<String>()
    func report(_ message: String) {
      if seen.insert(message).inserted { problems.append(message) }
    }
    for port in ports {
      if port == 0 || port == UInt32.max {
        report("Vsock port \(port) is not usable. Choose a whole number between 1 and \(UInt32.max - 1).")
      } else if port == 8080 {
        report("Vsock port 8080 is the Tart Guest Agent's, already served by the control socket.")
      }
    }
    if Set(ports).count != ports.count {
      report("Each vsock port may be given only once.")
    }
    return problems
  }

  // MARK: - Launch preflight

  /// Why the socket paths can't be handed to Tart.
  public enum PreflightError: Error, Equatable, LocalizedError {
    /// The VM's directory doesn't exist (or isn't a directory).
    case vmDirectoryMissing(String)
    /// The VM's directory isn't on a local filesystem.
    case vmDirectoryNotLocal(String)
    /// The VM's directory belongs to another user.
    case vmDirectoryNotOwnedByCurrentUser(String)
    /// Group or others may write to the VM's directory.
    case vmDirectoryWritableByOthers(String)
    /// The socket path doesn't fit `sockaddr_un.sun_path`.
    case pathTooLong(String)
    /// Something already occupies the socket path: any file, socket or symlink — even a
    /// dangling one counts, because `lstat` reports the link itself.
    case pathOccupied(String)

    public var errorDescription: String? {
      switch self {
      case .vmDirectoryMissing(let path): "The VM's directory is missing: \(path)"
      case .vmDirectoryNotLocal(let path):
        "The VM's directory isn't on a local disk: \(path). Vsock sockets need a local VM directory."
      case .vmDirectoryNotOwnedByCurrentUser(let path):
        "The VM's directory belongs to another user: \(path)"
      case .vmDirectoryWritableByOthers(let path):
        "The VM's directory is writable by group or others: \(path). Vsock sockets need a directory only you can write."
      case .pathTooLong(let path):
        "The socket path is too long for the system: \(path) is over \(maximumSocketPathLength) bytes."
      case .pathOccupied(let path):
        "Something already exists at \(path). Check whether it is still in use. Tartelette will not replace it."
      }
    }
  }

  /// Checks, right before `tart run` is spawned, that Tart can bind the socket paths safely.
  ///
  /// Tart 2.43 removes an existing socket file at the path before binding it, so these checks
  /// keep a third party's file from being destroyed: the VM's directory must be a local
  /// directory owned by the current user with no group/others write permission, and each
  /// socket path must be free. `lstat` is used on purpose so a dangling symlink counts as
  /// occupied too. Tartelette never unlinks; it only refuses to launch.
  ///
  /// Residual race, inherent to the upstream design: between this check and Tart's
  /// unlink-before-bind, a process running as the same user may still plant a socket at the
  /// path, and Tart would unlink it. The ownership and permission checks shrink that window
  /// to same-user processes; it cannot be closed from the client side.
  ///
  /// - Returns: the paths Tart will bind, for display and logs.
  @discardableResult
  public static func preflight(vmDirectory: URL, ports: [UInt32], currentUID: uid_t = getuid()) throws -> [String] {
    guard !ports.isEmpty else { return [] }

    let directoryPath = vmDirectory.path
    var directoryStat = stat()
    guard lstat(directoryPath, &directoryStat) == 0, UInt32(directoryStat.st_mode) & UInt32(S_IFMT) == UInt32(S_IFDIR)
    else {
      throw PreflightError.vmDirectoryMissing(directoryPath)
    }
    guard isLocalFileSystem(directoryPath) else {
      throw PreflightError.vmDirectoryNotLocal(directoryPath)
    }
    guard directoryStat.st_uid == currentUID else {
      throw PreflightError.vmDirectoryNotOwnedByCurrentUser(directoryPath)
    }
    // Group-writable or others-writable: 0o022.
    guard UInt32(directoryStat.st_mode) & 0o022 == 0 else {
      throw PreflightError.vmDirectoryWritableByOthers(directoryPath)
    }

    var paths: [String] = []
    for port in ports {
      let path = socketPath(in: vmDirectory, for: port)
      guard path.utf8.count <= maximumSocketPathLength else { throw PreflightError.pathTooLong(path) }
      var status = stat()
      guard lstat(path, &status) != 0, errno == ENOENT else { throw PreflightError.pathOccupied(path) }
      paths.append(path)
    }
    return paths
  }

  /// Whether the filesystem holding `path` is mounted local (`statfs` `MNT_LOCAL`).
  public static func isLocalFileSystem(_ path: String) -> Bool {
    var filesystem = statfs()
    guard statfs(path, &filesystem) == 0 else { return false }
    return filesystem.f_flags & UInt32(MNT_LOCAL) != 0
  }
}
