import Darwin
import Foundation

public enum LocalDatagramPeer {
  public static func problem(for path: String) -> String? {
    do {
      _ = try identity(of: path)
      return nil
    } catch { return String(describing: error) }
  }

  private struct InvalidPeer: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
  }

  package static func identity(of path: String) throws -> (dev_t, ino_t) {
    guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= VsockSockets.maximumSocketPathLength else {
      throw InvalidPeer("Enter an absolute Unix socket path of at most 103 bytes.")
    }
    let parent = (path as NSString).deletingLastPathComponent
    var folder = stat()
    guard lstat(parent, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
          folder.st_uid == geteuid(), folder.st_mode & 0o022 == 0, VsockSockets.isLocalFileSystem(parent) else {
      throw InvalidPeer("Use a local folder you own that other users can't write to.")
    }
    var file = stat()
    guard lstat(path, &file) == 0 else { throw InvalidPeer("The peer socket “\(path)” doesn't exist.") }
    guard file.st_mode & S_IFMT == S_IFSOCK else { throw InvalidPeer("“\(path)” isn't a Unix socket.") }
    guard file.st_uid == geteuid() else { throw InvalidPeer("The peer socket must belong to you.") }
    return (file.st_dev, file.st_ino)
  }
}
