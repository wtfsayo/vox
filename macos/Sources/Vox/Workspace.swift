import Darwin
import Foundation

// Launch Services can open another instance. Acquire this before any library cleanup.
final class Workspace {
  static let defaultRoot: URL = {
    if let path = ProcessInfo.processInfo.environment["VOX_DESKTOP_HOME"], path.hasPrefix("/") {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return URL.applicationSupportDirectory.appending(path: "Vox", directoryHint: .isDirectory)
  }()

  let root: URL
  private let descriptor: Int32

  init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let lock = root.appendingPathComponent(".lock")
    let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      close(fd)
      if code == EWOULDBLOCK { throw InUse() }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    descriptor = fd
  }

  struct InUse: LocalizedError {
    var errorDescription: String? {
      "Another copy of Vox has this library open. Switch to that window or quit it first."
    }
  }

  deinit { close(descriptor) }
}
