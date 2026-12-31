import AppKit
import CloudKit
import Combine
import CoreData
import CryptoKit
import Security

@MainActor
final class TranscriptSync {
  private static let identifier = "iCloud.org.wtfsayo.Vox"
  static let environment: String? = {
    guard let task = SecTaskCreateFromSelf(nil) else { return nil }
    func entitlement(_ key: String) -> Any? {
      SecTaskCopyValueForEntitlement(task, "com.apple.developer.\(key)" as CFString, nil)
    }
    guard let services = entitlement("icloud-services") as? [String], services.contains("CloudKit"),
      let ids = entitlement("icloud-container-identifiers") as? [String], ids.contains(identifier),
      let environment = entitlement("icloud-container-environment") as? String,
      ["Development", "Production"].contains(environment),
      entitlement("aps-environment") as? String == environment.lowercased()
    else { return nil }
    return environment
  }()

  static func account() async throws -> String {
    guard let environment else { throw CaptureError("This build isn’t signed for iCloud.") }
    let container = CKContainer(identifier: identifier)
    guard try await container.accountStatus() == .available else {
      throw CaptureError("Sign in to iCloud in System Settings, then try again.")
    }
    let user = try await container.userRecordID()
    return SHA256.hash(data: Data("\(environment):\(user.recordName)".utf8)).map {
      String(format: "%02x", $0)
    }.joined()
  }

  let mirror: RecordStore
  private var subscriptions = Set<AnyCancellable>()

  init(
    root: URL, account: String, changed: @escaping () -> Void, status: @escaping (String?) -> Void
  ) throws {
    let url = root.appendingPathComponent("Transcripts-\(account).sqlite")
    mirror = try RecordStore(url: url, entity: "Transcript", cloudIdentifier: Self.identifier)
    let center = NotificationCenter.default
    center.publisher(
      for: .NSPersistentStoreRemoteChange, object: mirror.container.persistentStoreCoordinator
    )
    .receive(on: DispatchQueue.main).sink { _ in changed() }.store(in: &subscriptions)
    center.publisher(
      for: NSPersistentCloudKitContainer.eventChangedNotification, object: mirror.container
    )
    .receive(on: DispatchQueue.main).sink { notification in
      guard
        let event = notification.userInfo?[
          NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
          as? NSPersistentCloudKitContainer.Event, event.endDate != nil
      else { return }
      if let error = event.error {
        status(error.localizedDescription)
      } else if event.type == .import {
        changed()
      } else if event.type == .export {
        status(nil)
      }
    }.store(in: &subscriptions)
    NSApp.registerForRemoteNotifications()
  }

  func stop() throws {
    subscriptions.removeAll()
    let coordinator = mirror.container.persistentStoreCoordinator
    for store in coordinator.persistentStores { try coordinator.remove(store) }
  }
}
