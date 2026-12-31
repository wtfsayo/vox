import Foundation

enum StoragePolicy {
  static func shouldMigrate(legacyExists: Bool, imported: Bool) -> Bool {
    legacyExists && !imported
  }

  static func shouldMirror(enabled: Bool, temporary: Bool, ready: Bool) -> Bool {
    enabled && !temporary && ready
  }

  static func acceptRemote(localPending: Bool, localModified: Date?, remoteModified: Date) -> Bool {
    guard !localPending else { return false }
    guard let localModified else { return true }
    return remoteModified > localModified
  }
}
