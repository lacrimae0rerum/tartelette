import Foundation
import Darwin
import TarteletteCore

/// One end of a local `--net-fd` transport: a connected Unix datagram socket carrying raw
/// Ethernet frames between the VM's network card and a local peer the user chose.
///
/// The socket is bound to a path inside its own private temporary folder (so the peer can send
/// frames back) and connected to the peer (so `tart run` receives only the peer's datagrams).
///
/// Cleanup removes only what this object created: its own socket file — and only while it is
/// still this socket, never a replacement someone else bound — and the private folder around
/// it. The peer's socket is never touched.
final class LocalDatagramSocket: @unchecked Sendable {
  /// The descriptor number the launched process receives the socket at. `tart run` requires a
  /// descriptor above 2; the spawn machinery only ever hands the child 0, 1, 2 (and this one),
  /// so 3 can't collide.
  static let inheritedDescriptor: Int32 = 3

  private let lock = NSLock()
  private var invalidated = false

  /// The bound path, inside `directory`. The peer sends frames here.
  let boundPath: String
  /// This socket's own private temporary folder.
  let directory: URL
  let fileDescriptor: Int32
  /// Inode of the bound socket file at bind time, so cleanup never unlinks someone else's file
  /// bound over the same path later.
  private var boundInode: ino_t = 0

  /// Creates the socket: a new private temporary folder, a bound datagram socket inside it and
  /// a connection to `peerPath`. Throws (cleaning up after itself) when anything fails.
  init(peerPath: String) throws {
    let peer = try LocalDatagramPeer.identity(of: peerPath)

    // The kernel caps a Unix socket path at 104 bytes, so the folder and file names stay short.
    // The temporary directory itself is per-user (mode 0700), and this folder gets its own
    // 0700 directory below it.
    let base = FileManager.default.temporaryDirectory
    let suffix = UUID().uuidString.prefix(16)
    let directory = base.appendingPathComponent("nfd-\(suffix)", isDirectory: true)
    self.directory = directory
    let boundPath = directory.appendingPathComponent("s.sock").path
    self.boundPath = boundPath

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

    let original = socket(AF_UNIX, SOCK_DGRAM, 0)
    // Keep the source clear of stdio and the child's target even when the app has closed stdio.
    let fd = original < 0 ? -1 : fcntl(original, F_DUPFD_CLOEXEC, Self.inheritedDescriptor + 1)
    let socketError = errno
    if original >= 0 { close(original) }
    fileDescriptor = fd
    var connected = false
    defer { if !connected { cleanup() } }
    guard fd >= 0 else {
      throw LocalDatagramSocketError(kind: .socket, path: boundPath, code: socketError)
    }

    let boundAddress = Self.unixAddress(boundPath)
    guard let boundAddress else {
      throw LocalDatagramSocketError(kind: .pathTooLong, path: boundPath)
    }
    let boundResult = boundAddress.withSockaddr { bind(fd, $0, $1) }
    guard boundResult == 0 else {
      throw LocalDatagramSocketError(kind: .bind, path: boundPath)
    }

    guard let inode = Self.inode(ofPath: boundPath) else {
      throw LocalDatagramSocketError(kind: .bind, path: boundPath)
    }
    boundInode = inode

    let peerAddress = Self.unixAddress(peerPath)
    guard let peerAddress else {
      throw LocalDatagramSocketError(kind: .pathTooLong, path: peerPath)
    }
    let connectResult = peerAddress.withSockaddr { connect(fd, $0, $1) }
    guard connectResult == 0 else {
      throw LocalDatagramSocketError(kind: .connect, path: peerPath)
    }
    guard try LocalDatagramPeer.identity(of: peerPath) == peer else {
      throw LocalDatagramSocketError(kind: .connect, path: peerPath, code: ESTALE)
    }
    connected = true
  }

  deinit { cleanup() }

  /// Idempotent. Closes the socket, unlinks the bound path — unless someone else rebound it
  /// meanwhile — and removes the private folder when it is empty.
  func cleanup() {
    lock.lock()
    guard !invalidated else {
      lock.unlock()
      return
    }
    invalidated = true
    lock.unlock()

    if fileDescriptor >= 0 { close(fileDescriptor) }
    if Self.inode(ofPath: boundPath) == boundInode {
      unlink(boundPath)
    }
    // Fails harmlessly (and leaves the folder) if anything else is inside — nothing of ours
    // ever is.
    rmdir(directory.path)
  }

  // MARK: - Sockaddress helpers

  private static func inode(ofPath path: String) -> ino_t? {
    var status = stat()
    guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else { return nil }
    return status.st_ino
  }

  /// A `sockaddr_un` for `path`, or nil when the path can't fit in `sun_path`.
  private static func unixAddress(_ path: String) -> UnixSocketAddress? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8CString.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    return UnixSocketAddress(path: path)
  }
}

/// Bridges a path to a `sockaddr_un` for the C calls: `withSockaddr` hands over the raw pointer
/// and the address length the kernel expects (family + path, not the struct's padded size).
private struct UnixSocketAddress {
  let path: String

  func withSockaddr<Result>(_ body: (UnsafeMutablePointer<sockaddr>, socklen_t) -> Result) -> Result {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
    let length = socklen_t(pathOffset + bytes.count)
    address.sun_len = UInt8(length)
    return bytes.withUnsafeBufferPointer { source in
      withUnsafeMutableBytes(of: &address) { raw in
        raw.baseAddress!.advanced(by: pathOffset).copyMemory(from: source.baseAddress!, byteCount: source.count)
        return raw.baseAddress!.assumingMemoryBound(to: sockaddr_un.self)
          .withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
      }
    }
  }
}

struct LocalDatagramSocketError: Error, CustomStringConvertible, Sendable {
  enum Kind: Sendable { case socket, pathTooLong, bind, connect }
  let kind: Kind
  let path: String

  private let code: Int32

  init(kind: Kind, path: String, code: Int32 = errno) {
    self.kind = kind
    self.path = path
    self.code = code
  }

  var description: String {
    switch kind {
    case .socket: "Couldn't create the local datagram socket: \(String(cString: strerror(code)))"
    case .pathTooLong: "The local socket path “\(path)” is too long for a Unix socket."
    case .bind: "Couldn't bind the local datagram socket at “\(path)”: \(String(cString: strerror(code)))"
    case .connect: "Couldn't connect to the peer socket “\(path)”: \(String(cString: strerror(code)))"
    }
  }
}
