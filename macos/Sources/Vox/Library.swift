import CloudKit
import Combine
import Darwin
import Foundation

enum EntryKind: String, Codable, Sendable { case file, meeting, dictation }
enum JobState: String, Codable, Sendable { case queued, processing, ready, failed, cancelled }

struct LibraryEntry: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var title: String
  var date: Date
  var kind: EntryKind
  var state: JobState
  var audio: URL?
  var text: String
  var error: String?
  var warnings: [String]
  var plan: VoxPlan
  var previousText: String?
  var temporary: Bool
  // Older indexes have no marker. A retry must retain even an empty result.
  var retainedTranscript: Bool?

  var hasTranscript: Bool {
    Safety.hasTranscript(
      ready: state == .ready, retained: retainedTranscript == true,
      hasText: !text.isEmpty, hasPrevious: previousText != nil)
  }

  func matches(_ query: String) -> Bool {
    query.isEmpty || title.localizedStandardContains(query) || text.localizedStandardContains(query)
      || previousText?.localizedStandardContains(query) == true
  }
}

@MainActor
final class Library: ObservableObject {
  @Published private(set) var entries: [LibraryEntry] = []
  @Published var problem: String?
  var onEdit: ((UUID) -> Void)?
  var onCompletion: ((UUID) -> Void)?
  @Published private(set) var audioRevision = 0

  var onRemoval: ((UUID) -> Void)?
  @Published private(set) var syncEnabled = false
  @Published private(set) var connecting = false
  @Published private(set) var syncError: String?
  private var store: LibraryStore?
  private var sync: TranscriptSync?
  private var connection: Task<Void, Never>?
  private var accountChanges: AnyCancellable?
  private let defaults: UserDefaults
  private let accountKey = "transcriptSyncAccount"

  private let root: URL
  private let transcribe: @Sendable (URL, VoxPlan) async throws -> String
  private var managed = Set<UUID>()
  private var textOnly = Set<UUID>()
  private var edited = Set<UUID>()
  private var current: UUID?
  private var worker: Task<Void, Never>?
  private var pendingEdit: Task<Void, Never>?
  private var unsaved = false
  private var needsReload = false
  private var stopped = false
  private var temporaryURL: URL { root.appendingPathComponent("Temporary", isDirectory: true) }

  init(
    root: URL, defaults: UserDefaults = .standard,
    transcribe: @escaping @Sendable (URL, VoxPlan) async throws -> String = {
      try await VoxCLI.transcribe($0, plan: $1)
    }
  ) {
    self.root = root.standardizedFileURL
    self.defaults = defaults
    self.transcribe = transcribe
    let files = FileManager.default
    do {
      let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
      try files.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: permissions)
      try files.setAttributes(permissions, ofItemAtPath: root.path)
      try files.createDirectory(
        at: temporaryURL, withIntermediateDirectories: true, attributes: permissions)
      let store = try LibraryStore(root: root)
      self.store = store
      let saved = store.items.values
      managed = Set(saved.lazy.filter(\.managed).map(\.entry.id))
      textOnly = Set(saved.lazy.filter(\.textOnly).map(\.entry.id))
      edited = Set(saved.lazy.filter(\.edited).map(\.entry.id))
      entries = saved.map(\.entry).sorted { $0.date > $1.date }
      for i in entries.indices where entries[i].state == .processing {
        entries[i].state = .queued
      }
      do {
        for directory in try temporaryRecoveries(excluding: Set(entries.map(\.id)))
        where Session.transcribed(in: directory) {
          removeSession(directory)
        }
      } catch {
        problem = "Vox couldn’t check temporary recordings. \(error.localizedDescription)"
      }
      for entry in entries where entry.state == .ready && textOnly.contains(entry.id) {
        releaseAudio(entry)
      }
      advance()
    } catch {
      problem =
        "Can’t open the library. \(error.localizedDescription) The existing index won’t be overwritten."
    }
  }

  func resumeSync() {
    guard TranscriptSync.environment != nil, defaults.string(forKey: accountKey) != nil else {
      return
    }
    syncEnabled = true
    setSync(true)
  }

  func setSync(_ enabled: Bool) {
    guard !stopped else { return }
    connection?.cancel()
    syncError = nil
    if !enabled {
      connecting = false
      accountChanges = nil
      defaults.removeObject(forKey: accountKey)
      syncEnabled = false
      do { try sync?.stop() } catch { syncError = error.localizedDescription }
      sync = nil
      return
    }
    guard store != nil else {
      syncError = "Open the local library before connecting to iCloud."
      return
    }
    if let sync {
      do { try sync.stop() } catch {
        syncError = error.localizedDescription
        return
      }
      self.sync = nil
    }
    connecting = true
    accountChanges = NotificationCenter.default.publisher(for: .CKAccountChanged)
      .receive(on: DispatchQueue.main).sink { [weak self] _ in
        self?.setSync(false)
        self?.syncError = "Your iCloud account changed. Turn sync on again to share this library."
      }
    connection = Task { [weak self] in
      do {
        let account = try await TranscriptSync.account()
        guard let self, !Task.isCancelled else { return }
        if let prior = defaults.string(forKey: accountKey), prior != account {
          setSync(false)
          syncError = "Your iCloud account changed. Turn sync on again to share this library."
          return
        }
        sync = try TranscriptSync(
          root: root, account: account,
          changed: { [weak self] in
            self?.reconcile(reload: true)
          }, status: { [weak self] error in self?.syncError = error })
        defaults.set(account, forKey: accountKey)
        syncEnabled = true
        connecting = false
        _ = flush()
      } catch {
        guard !Task.isCancelled else { return }
        self?.connecting = false
        self?.syncError = error.localizedDescription
      }
    }
  }

  private func reconcile(reload: Bool) {
    guard let sync, let store, !stopped else { return }
    do {
      if reload || needsReload {
        needsReload = true
        try sync.mirror.reload()
        needsReload = false
      }
      guard pendingEdit == nil, !unsaved else { return }
      let changed = try store.reconcile(with: sync.mirror)
      guard !changed.isEmpty else { return }
      for id in changed {
        if let item = store.items[id] {
          if let i = position(id) {
            entries[i] = item.entry
          } else {
            entries.append(item.entry)
          }
          if item.edited { edited.insert(id) } else { edited.remove(id) }
          onEdit?(id)
        } else if let i = position(id) {
          entries.remove(at: i)
          edited.remove(id)
          onRemoval?(id)
        }
      }
      audioRevision += 1
      entries.sort { $0.date > $1.date }
    } catch {
      syncError = error.localizedDescription
    }
  }

  func enqueue(
    id: UUID, url: URL, kind: EntryKind, plan: VoxPlan, warnings: [String],
    temporary: Bool, keepAudio: Bool
  ) {
    guard !stopped, !entries.contains(where: { $0.id == id }) else { return }
    let date = Date()
    let title: String
    switch kind {
    case .file: title = url.deletingPathExtension().lastPathComponent
    case .meeting: title = "Meeting · \(date.formatted(date: .abbreviated, time: .shortened))"
    case .dictation: title = "Dictation · \(date.formatted(date: .abbreviated, time: .shortened))"
    }
    let entry = LibraryEntry(
      id: id, title: title, date: date, kind: kind, state: .queued,
      audio: url, text: "", warnings: warnings, plan: plan, temporary: temporary)
    if kind != .file && url.standardizedFileURL.path == recording(entry).path {
      managed.insert(id)
    }
    if kind == .dictation && !temporary && !keepAudio { textOnly.insert(id) }
    if !temporary { audioRevision += 1 }
    entries.insert(entry, at: 0)
    if !temporary { save() }
    advance()
  }

  func cancel(_ id: UUID) {
    guard let i = position(id), [.queued, .processing].contains(entries[i].state) else { return }
    if entries[i].state == .processing { interrupt() }
    entries[i].state = .cancelled
    if !entries[i].temporary { save() }
    onCompletion?(id)
    advance()
  }

  func retry(_ id: UUID, plan: VoxPlan) {
    guard let i = position(id), entries[i].audio != nil,
      ![.queued, .processing].contains(entries[i].state)
    else { return }
    if entries[i].hasTranscript { entries[i].retainedTranscript = true }
    entries[i].plan = plan
    entries[i].error = nil
    entries[i].state = .queued
    if !entries[i].temporary { save() }
    advance()
  }

  func edit(_ id: UUID, text: String) {
    guard let i = position(id), entries[i].text != text else { return }
    let temporary = entries[i].temporary
    entries[i].text = text
    if entries[i].state != .ready { entries[i].retainedTranscript = true }
    edited.insert(id)
    onEdit?(id)
    guard !temporary else { return }
    pendingEdit?.cancel()
    pendingEdit = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      if !Task.isCancelled { self?.save() }
    }
  }

  func saveDictation(_ id: UUID, keepAudio: Bool) {
    guard !stopped, let i = position(id) else { return }
    let original = entries[i]
    guard original.kind == .dictation, original.temporary, original.hasTranscript,
      original.state != .queued, original.state != .processing
    else { return }
    var saved = original
    saved.temporary = false
    let owned = managed.contains(id)
    let source = recording(original)
    let promote = keepAudio && owned && original.audio?.standardizedFileURL.path == source.path
    if promote {
      guard Self.readable(source),
        (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
      else {
        problem = "Vox can’t read the original recording. Save the text only or locate the audio."
        return
      }
      let destination = recording(saved)
      let folder = destination.deletingLastPathComponent()
      let files = FileManager.default
      // Both locations share the library volume. Keep the original link until
      // the index commits, without copying a potentially long recording.
      do {
        try files.createDirectory(
          at: folder.deletingLastPathComponent(),
          withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(
          at: folder, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        do {
          try files.linkItem(at: source, to: destination)
        } catch {
          removeSession(folder)
          throw error
        }
        saved.audio = destination
      } catch {
        problem =
          "Vox couldn’t save the audio. Your dictation is still temporary. \(error.localizedDescription)"
        return
      }
    } else {
      if !keepAudio {
        saved.audio = nil
      } else if let audio = original.audio, !Self.readable(audio) {
        problem = "Vox can’t read the replacement. Save the text only or locate the audio."
        return
      }
      managed.remove(id)
    }
    entries[i] = saved
    guard save() else {
      entries[i] = original
      if owned {
        managed.insert(id)
        if promote { removeRecording(saved) }
      }
      return
    }
    audioRevision += 1
    if owned { removeSession(source.deletingLastPathComponent()) }
  }

  @discardableResult
  func locate(_ id: UUID, url: URL) -> Bool {
    guard !stopped, let i = position(id), entries[i].audio != nil,
      ![.queued, .processing].contains(entries[i].state)
    else { return false }
    let original = entries[i]
    let owned = managed.contains(id)
    let source = recording(original)
    let resolved = url.resolvingSymlinksInPath()
    guard Self.readable(resolved) else {
      problem = "Choose a readable audio or video file on this Mac."
      return false
    }
    if owned && Self.sameFile(source, resolved) {
      if original.temporary { entries[i].audio = source } else { audioRevision += 1 }
      return true
    }
    let path = resolved.path.lowercased()
    guard !path.hasPrefix(temporaryURL.resolvingSymlinksInPath().path.lowercased() + "/"),
      !path.hasPrefix(
        root.appendingPathComponent("Meetings").resolvingSymlinksInPath().path.lowercased() + "/")
    else {
      problem = "Choose a file outside Vox’s recording folders."
      return false
    }

    entries[i].audio = resolved
    // A temporary take still owns its original session until Save or dismissal.
    if original.temporary { return true }
    managed.remove(id)
    guard save() else {
      entries[i] = original
      if owned { managed.insert(id) }
      return false
    }
    audioRevision += 1
    if owned { removeRecording(original) }
    return true
  }

  func delete(_ id: UUID) {
    guard let i = position(id) else { return }
    let entry = entries[i]
    if entry.state == .processing { interrupt() }
    if !entry.temporary { audioRevision += 1 }
    entries.remove(at: i)
    let owned = managed.remove(id) != nil
    let discard = textOnly.remove(id) != nil
    let hadEdits = edited.remove(id) != nil
    if !entry.temporary && !save() {
      var restored = entry
      if restored.state == .processing { restored.state = .queued }
      entries.insert(restored, at: i)
      if owned { managed.insert(id) }
      if discard { textOnly.insert(id) }
      if hadEdits { edited.insert(id) }
    } else {
      if owned && entry.temporary {
        removeSession(recording(entry).deletingLastPathComponent())
      } else if owned {
        removeRecording(entry)
      }
      onRemoval?(id)
    }
    advance()
  }

  func export(_ id: UUID, to url: URL) throws {
    guard let i = position(id) else { throw CocoaError(.fileNoSuchFile) }
    // The leaf is new. Resolve the existing parent so a folder alias cannot
    // put an export among files Vox clears on dismissal or quit.
    let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
    let destination = folder.appendingPathComponent(url.lastPathComponent).path.lowercased()
    let base = root.resolvingSymlinksInPath()
    let meetings = base.appendingPathComponent("Meetings").resolvingSymlinksInPath()
    guard url.isFileURL,
      !(folder.standardizedFileURL.path.lowercased() == base.path.lowercased()
        && Self.reservedName(url.lastPathComponent.lowercased())),
      !destination.hasPrefix(temporaryURL.resolvingSymlinksInPath().path.lowercased() + "/"),
      !(destination.hasPrefix(meetings.path.lowercased() + "/")
        && Session.files.contains(url.lastPathComponent.lowercased()))
    else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    try Data(entries[i].text.utf8).write(to: url, options: .withoutOverwriting)
  }

  private static func reservedName(_ name: String) -> Bool {
    name == "library.json" || name.hasPrefix("library.sqlite")
      || name.hasPrefix("transcripts-") && name.contains(".sqlite")
  }

  // An unreadable index is left untouched. It must not trap the user in Vox
  // unless there is new, durable work which we cannot save.
  func flush() -> Bool {
    if store == nil && !entries.contains(where: { !$0.temporary }) { return true }
    return save()
  }

  func temporaryRecoveries(excluding indexed: Set<UUID>) throws -> [URL] {
    // Without an index we cannot distinguish an unfinished take from saved
    // audio that an earlier version left in Temporary after Locate.
    guard store != nil else { return [] }
    let sessions = try Session.interrupted(in: temporaryURL, excluding: indexed)
    guard !sessions.isEmpty else { return [] }
    let protected = Set(
      entries.compactMap { entry -> String? in
        guard !entry.temporary, let audio = entry.audio else { return nil }
        return audio.resolvingSymlinksInPath().deletingLastPathComponent().path.lowercased()
      })
    return sessions.filter { !protected.contains($0.resolvingSymlinksInPath().path.lowercased()) }
  }

  func discardTemporaryAudio(interrupted: [URL]) -> Bool {
    // Only remove interrupted takes covered by the quit confirmation.
    for directory in interrupted
    where directory.deletingLastPathComponent().standardizedFileURL
      == temporaryURL.standardizedFileURL
    {
      guard removeSession(directory) else { return false }
    }
    for entry in entries where entry.temporary && managed.contains(entry.id) {
      guard removeSession(recording(entry).deletingLastPathComponent()) else { return false }
    }
    for entry in entries where entry.temporary {
      if entry.state == .processing { interrupt() }
      managed.remove(entry.id)
      edited.remove(entry.id)
    }
    entries.removeAll { $0.temporary }
    return true
  }

  func shutdown() {
    connection?.cancel()
    accountChanges = nil
    stopped = true
    interrupt()
    for i in entries.indices where entries[i].state == .processing { entries[i].state = .queued }
    _ = discardTemporaryAudio(interrupted: [])
    _ = flush()
    do { try sync?.stop() } catch { syncError = error.localizedDescription }
    sync = nil
  }

  private func position(_ id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

  private func interrupt() {
    current = nil
    worker?.cancel()
    worker = nil
  }

  private static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
    var a = stat()
    var b = stat()
    return lstat(lhs.path, &a) == 0 && lstat(rhs.path, &b) == 0
      && a.st_dev == b.st_dev && a.st_ino == b.st_ino
  }

  nonisolated static func readable(_ url: URL) -> Bool {
    url.isFileURL && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      && FileManager.default.isReadableFile(atPath: url.path)
  }

  private func advance() {
    // New entries are inserted at the front. Keep FIFO order within each
    // priority and only choose a new job once the running one has ended.
    guard !stopped, current == nil,
      let i = entries.lastIndex(where: { $0.state == .queued && $0.kind == .dictation })
        ?? entries.lastIndex(where: { $0.state == .queued })
    else { return }
    let url = entries[i].audio
    let id = entries[i].id
    let plan = entries[i].plan
    let nonce = UUID()
    current = nonce
    entries[i].state = .processing
    worker = Task.detached(priority: .userInitiated) { [weak self, transcribe] in
      let result: Result<String, Error>
      do {
        try Task.checkCancellation()
        guard let url, Self.readable(url) else { throw CocoaError(.fileReadNoSuchFile) }
        result = .success(try await transcribe(url, plan))
      } catch {
        result = .failure(error)
      }
      await self?.finish(id, nonce: nonce, result: result)
    }
  }

  private func finish(_ id: UUID, nonce: UUID, result: Result<String, Error>) {
    let index = position(id)
    guard
      Safety.canPublish(
        current: current, completed: nonce, exists: index != nil, cancelled: Task.isCancelled),
      let i = index
    else { return }
    current = nil
    worker = nil
    var changed = false
    switch result {
    case .success(let text):
      if entries[i].text != text {
        // Repeated retries must not evict a correction with a machine draft.
        if edited.remove(id) != nil || (entries[i].previousText == nil && !entries[i].text.isEmpty)
        {
          entries[i].previousText = entries[i].text
        }
        entries[i].text = text
        changed = true
      }
      entries[i].state = .ready
      if entries[i].temporary && managed.contains(id) {
        do {
          try Session.markTranscribed(in: recording(entries[i]).deletingLastPathComponent())
        } catch {
          problem =
            "Vox couldn’t mark the temporary recording as complete. \(error.localizedDescription)"
        }
      }
    case .failure(let error):
      if !entries[i].temporary { audioRevision += 1 }
      entries[i].state = .failed
      if (error as? CocoaError)?.code == .fileReadNoSuchFile {
        entries[i].error = "Can’t read the recording. Locate the file, then retry."
      } else {
        entries[i].error = error.localizedDescription
      }
    }
    if !entries[i].temporary, save(), textOnly.contains(id), let saved = position(id),
      entries[saved].state == .ready
    {
      releaseAudio(entries[saved])
    }
    if changed { onEdit?(id) }
    onCompletion?(id)
    advance()
  }

  // Never discard a dictation until its transcript has reached the index. A crash
  // between the two commits leaves a ready text-only entry for startup cleanup.
  private func releaseAudio(_ entry: LibraryEntry) {
    guard let i = position(entry.id) else { return }
    if managed.contains(entry.id) && !removeRecording(entry) { return }
    audioRevision += 1
    entries[i].audio = nil
    managed.remove(entry.id)
    textOnly.remove(entry.id)
    save()
  }

  private func recording(_ entry: LibraryEntry) -> URL {
    let base =
      entry.temporary ? temporaryURL : root.appendingPathComponent("Meetings", isDirectory: true)
    return base.appendingPathComponent(entry.id.uuidString, isDirectory: true)
      .appendingPathComponent("recording.wav")
  }

  @discardableResult
  private func removeRecording(_ entry: LibraryEntry) -> Bool {
    let url = recording(entry)
    guard entry.kind != .file, entry.audio?.standardizedFileURL.path == url.path else {
      return false
    }
    return removeSession(url.deletingLastPathComponent())
  }

  @discardableResult
  func removeSession(_ directory: URL) -> Bool {
    let parent = directory.deletingLastPathComponent()
    let name = directory.lastPathComponent
    guard UUID(uuidString: name)?.uuidString == name,
      ["Meetings", "Temporary"].contains(parent.lastPathComponent),
      parent.deletingLastPathComponent().standardizedFileURL.path == root.path
    else { return false }
    // Anchor both opens. A replaced Meetings or UUID symlink must never turn
    // dismissal into deletion of a file in another folder.
    let base = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard base >= 0 else {
      if errno == ENOENT { return true }
      problem = "Can’t open the recording folder. Check its permissions."
      return false
    }
    defer { close(base) }
    let session = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard session >= 0 else {
      if errno == ENOENT { return true }
      problem = "Can’t open the recording folder. Check its permissions."
      return false
    }
    defer { close(session) }
    for name in Session.files {
      if unlinkat(session, name, 0) != 0 && errno != ENOENT {
        problem = "Can’t remove \(name). Check the recording folder’s permissions."
        return false
      }
    }
    // Leave user exports and any other files in place.
    if unlinkat(base, name, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY && errno != ENOENT {
      problem = "Can’t remove the empty recording folder. Check its permissions."
      return false
    }
    return true
  }

  @discardableResult
  private func save() -> Bool {
    pendingEdit?.cancel()
    pendingEdit = nil
    guard let store else {
      problem = "Vox can’t save changes to this library. Export your text before quitting."
      return false
    }
    do {
      try store.save(
        entries, managed: managed, textOnly: textOnly, edited: edited, syncing: syncEnabled)
      unsaved = false
      reconcile(reload: false)
      return true
    } catch {
      unsaved = true
      problem =
        "Can’t save library changes. \(error.localizedDescription) Export your text before quitting."
      return false
    }
  }
}
