import CloudKit
import CoreData
import Foundation

// Each Library item is a separate transaction participant. A nil payload is a
// deletion, not an absent row: a Mac that was offline must not revive the text.
@MainActor
final class RecordStore {
  struct Record {
    let modified: Date
    let payload: Data?
  }

  let container: NSPersistentContainer
  private let entity: String
  private let file: URL
  private let fileNumber: NSNumber
  private var context: NSManagedObjectContext { container.viewContext }
  private var rows: [UUID: NSManagedObject] = [:]

  init(url: URL, entity: String, cloudIdentifier: String? = nil) throws {
    self.entity = entity
    self.file = url
    let description = NSEntityDescription()
    description.name = entity
    description.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
    func attribute(_ name: String, _ type: NSAttributeType) -> NSAttributeDescription {
      let field = NSAttributeDescription()
      field.name = name
      field.attributeType = type
      field.isOptional = true
      return field
    }
    let payload = attribute("payload", .binaryDataAttributeType)
    payload.allowsExternalBinaryDataStorage = true
    description.properties = [
      attribute("identifier", .UUIDAttributeType), attribute("modified", .dateAttributeType),
      payload,
    ]
    let model = NSManagedObjectModel()
    model.entities = [description]
    let store = NSPersistentStoreDescription(url: url)
    store.shouldAddStoreAsynchronously = false
    if let cloudIdentifier {
      let options = NSPersistentCloudKitContainerOptions(containerIdentifier: cloudIdentifier)
      options.databaseScope = .private
      store.cloudKitContainerOptions = options
      store.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
      store.setOption(
        true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
      container = NSPersistentCloudKitContainer(name: entity, managedObjectModel: model)
    } else {
      container = NSPersistentContainer(name: entity, managedObjectModel: model)
    }
    container.persistentStoreDescriptions = [store]
    var failure: Error?
    container.loadPersistentStores { _, error in failure = error }
    if let failure { throw failure }
    let files = FileManager.default
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    guard let number = try files.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
    else { throw CocoaError(.fileReadUnknown) }
    self.fileNumber = number
    try reload()
  }

  func reload() throws {
    context.reset()
    let fetched = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity))
    rows.removeAll(keepingCapacity: true)
    for row in fetched {
      guard let id = row.value(forKey: "identifier") as? UUID,
        let date = row.value(forKey: "modified") as? Date
      else { throw CocoaError(.fileReadCorruptFile) }
      // CloudKit has no unique constraints. Two offline first imports can
      // create independent records for the same original Library ID.
      if let prior = rows[id] {
        guard container is NSPersistentCloudKitContainer else {
          throw CocoaError(.fileReadCorruptFile)
        }
        if date <= prior.value(forKey: "modified") as! Date {
          context.delete(row)
          continue
        }
        context.delete(prior)
      }
      rows[id] = row
    }
    if context.hasChanges { try context.save() }
  }

  var ids: Dictionary<UUID, NSManagedObject>.Keys { rows.keys }

  func record(_ id: UUID) -> Record? {
    guard let row = rows[id] else { return nil }
    return Record(
      modified: row.value(forKey: "modified") as! Date,
      payload: row.value(forKey: "payload") as? Data)
  }

  func commit(_ changes: [UUID: Record], removing: Set<UUID> = []) throws {
    guard !changes.isEmpty || !removing.isEmpty else { return }
    // SQLite can still commit to an unlinked inode. That is not a durable
    // transcript and must never authorize removal of the source recording.
    guard
      try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        == fileNumber
    else { throw CocoaError(.fileWriteUnknown) }
    var inserted: [UUID: NSManagedObject] = [:]
    for (id, record) in changes {
      let row: NSManagedObject
      if let existing = rows[id] {
        row = existing
      } else {
        row = NSEntityDescription.insertNewObject(forEntityName: entity, into: context)
        row.setValue(id, forKey: "identifier")
        inserted[id] = row
      }
      row.setValue(record.modified, forKey: "modified")
      row.setValue(record.payload, forKey: "payload")
    }
    for id in removing { if let row = rows[id] { context.delete(row) } }
    do { try context.save() } catch {
      context.rollback()
      throw error
    }
    for id in removing { rows.removeValue(forKey: id) }
    rows.merge(inserted) { _, new in new }
  }
}

extension LibraryEntry {
  fileprivate var canSyncTranscript: Bool {
    hasTranscript && state != .queued && state != .processing
  }
}

struct SavedItem: Codable, Equatable {
  var entry: LibraryEntry
  var managed: Bool
  var textOnly: Bool
  var edited: Bool
}

@MainActor
final class LibraryStore {
  private struct LegacyIndex: Decodable {
    let entries: [LibraryEntry]
    let managed: Set<UUID>
    let textOnly: Set<UUID>
    let edited: Set<UUID>
  }

  private let database: RecordStore
  private(set) var items: [UUID: SavedItem] = [:]
  private static let migration = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

  init(root: URL) throws {
    database = try RecordStore(
      url: root.appendingPathComponent("Library.sqlite"), entity: "LibraryItem")
    let legacy = root.appendingPathComponent("library.json")
    let imported = database.record(Self.migration) != nil
    if !imported {
      var batch: [UUID: RecordStore.Record] = [Self.migration: .init(modified: .now, payload: nil)]
      if StoragePolicy.shouldMigrate(
        legacyExists: FileManager.default.fileExists(atPath: legacy.path), imported: imported)
      {
        let index = try JSONDecoder().decode(LegacyIndex.self, from: Data(contentsOf: legacy))
        for entry in index.entries where !entry.temporary {
          let id = entry.id
          guard batch[id] == nil else { throw CocoaError(.fileReadCorruptFile) }
          let item = SavedItem(
            entry: entry, managed: index.managed.contains(id),
            textOnly: index.textOnly.contains(id), edited: index.edited.contains(id))
          batch[id] = .init(modified: entry.date, payload: try PropertyListEncoder().encode(item))
        }
      }
      try database.commit(batch)
    }
    for id in database.ids where id != Self.migration {
      guard let data = database.record(id)?.payload else { continue }
      var item = try PropertyListDecoder().decode(SavedItem.self, from: data)
      if item.entry.state != .ready && item.edited {
        item.entry.retainedTranscript = true
      }
      guard item.entry.id == id, !item.entry.temporary else {
        throw CocoaError(.fileReadCorruptFile)
      }
      items[id] = item
    }
  }

  func save(
    _ entries: [LibraryEntry], managed: Set<UUID>, textOnly: Set<UUID>, edited: Set<UUID>,
    syncing: Bool
  ) throws {
    var removed = Set(items.keys)
    var changed: [UUID: SavedItem] = [:]
    var batch: [UUID: RecordStore.Record] = [:]
    for entry in entries where !entry.temporary {
      let id = entry.id
      removed.remove(id)
      let item = SavedItem(
        entry: entry, managed: managed.contains(id), textOnly: textOnly.contains(id),
        edited: edited.contains(id))
      let prior = items[id]
      guard item != prior else { continue }
      let newText =
        entry.hasTranscript
        && (prior?.entry.text != entry.text || prior?.entry.hasTranscript != true)
      let date = newText ? Date() : database.record(id)?.modified ?? entry.date
      batch[id] = .init(modified: date, payload: try PropertyListEncoder().encode(item))
      changed[id] = item
    }
    var purge = removed
    if syncing {
      for id in removed where items[id]?.entry.hasTranscript == true {
        batch[id] = .init(modified: .now, payload: nil)
        purge.remove(id)
      }
    }
    try database.commit(batch, removing: purge)
    for id in removed { items.removeValue(forKey: id) }
    items.merge(changed) { _, new in new }
  }

  // Only the current transcript and its display metadata cross the device
  // boundary. No URLs, retry arguments, older drafts, diagnostics or ownership.
  private struct Transcript: Codable {
    let title: String
    let date: Date
    let kind: EntryKind
    let text: String
    let language: String
    let engine: String
  }

  func reconcile(with mirror: RecordStore) throws -> Set<UUID> {
    var outgoing: [UUID: RecordStore.Record] = [:]
    var incoming: [UUID: RecordStore.Record] = [:]
    var updates: [UUID: SavedItem] = [:]
    for id in Set(database.ids).union(mirror.ids) where id != Self.migration {
      let local = database.record(id)
      let remote = mirror.record(id)
      let item = items[id]
      let pending = item.map { !$0.entry.canSyncTranscript } ?? false
      if let remote,
        StoragePolicy.acceptRemote(
          localPending: pending, localModified: local?.modified,
          remoteModified: remote.modified)
      {
        var updated: SavedItem?
        if let data = remote.payload {
          let transcript = try PropertyListDecoder().decode(Transcript.self, from: data)
          if var existing = item {
            if existing.entry.text != transcript.text {
              existing.entry.previousText = existing.entry.text
              existing.entry.text = transcript.text
              existing.edited = true
            }
            updated = existing
          } else {
            let plan = VoxPlan(
              language: transcript.language, engine: transcript.engine,
              downloadBytes: 0, cached: false, note: nil, replay: [])
            let entry = LibraryEntry(
              id: id, title: transcript.title, date: transcript.date,
              kind: transcript.kind, state: .ready, text: transcript.text, warnings: [], plan: plan,
              temporary: false)
            updated = SavedItem(entry: entry, managed: false, textOnly: false, edited: false)
          }
        } else if var existing = item, existing.managed {
          existing.entry.state = .cancelled
          existing.entry.retainedTranscript = nil
          existing.entry.text = ""
          existing.entry.previousText = nil
          existing.entry.error =
            "The transcript was deleted in iCloud. The recording is still on this Mac."
          existing.edited = false
          updated = existing
        }
        if let updated { updates[id] = updated }
        incoming[id] = .init(
          modified: remote.modified,
          payload: try updated.map { try PropertyListEncoder().encode($0) })
      } else if let local, local.modified > (remote?.modified ?? .distantPast) {
        if let entry = item?.entry {
          guard
            StoragePolicy.shouldMirror(
              enabled: true, temporary: entry.temporary, ready: entry.canSyncTranscript)
          else { continue }
          let transcript = Transcript(
            title: entry.title, date: entry.date, kind: entry.kind, text: entry.text,
            language: entry.plan.language, engine: entry.plan.engine)
          outgoing[id] = .init(
            modified: local.modified, payload: try PropertyListEncoder().encode(transcript))
        } else {
          outgoing[id] = local
        }
      }
    }
    try mirror.commit(outgoing)
    try database.commit(incoming)
    for id in incoming.keys { items[id] = updates[id] }
    return Set(incoming.keys)
  }
}
