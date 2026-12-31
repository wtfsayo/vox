import Foundation
import XCTest

@testable import Vox

@MainActor
private final class PendingTranscriptions {
  private(set) var calls: [URL] = []
  private var pending: [CheckedContinuation<String, Never>] = []

  func read(_ url: URL) async -> String {
    calls.append(url)
    return await withCheckedContinuation { pending.append($0) }
  }

  // Deliver even after cancellation, as an inference backend might do.
  func deliver(_ text: String) { pending.removeFirst().resume(returning: text) }
}

final class LibraryTests: XCTestCase {
  private let plan = VoxPlan(
    language: "en", engine: "tinyasr", downloadBytes: 0, cached: true,
    note: nil, replay: ["-l", "en", "-m", "tinyasr"])
  private let files = FileManager.default
  private let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString)
  private var root: URL { sandbox.appendingPathComponent("Library") }

  override func tearDownWithError() throws {
    if files.fileExists(atPath: sandbox.path) { try files.removeItem(at: sandbox) }
  }

  private func makeFile(_ name: String) throws -> URL {
    let url = sandbox.appendingPathComponent(name)
    try files.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("source".utf8).write(to: url)
    return url
  }

  @MainActor
  private func until(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      if ContinuousClock.now >= deadline { throw POSIXError(.ETIMEDOUT) }
      await Task.yield()
    }
  }

  @MainActor
  func testDeletingRunningAndCancellingQueuedDoesNotPublishLateOutput() async throws {
    let pending = PendingTranscriptions()
    let library = Library(root: root) { url, _ in await pending.read(url) }
    let a = UUID()
    let b = UUID()
    let c = UUID()
    let original = try makeFile("first.wav")
    let third = try makeFile("third.wav")
    for (id, url) in [(a, original), (b, try makeFile("second.wav")), (c, third)] {
      library.enqueue(
        id: id, url: url, kind: .file, plan: plan, warnings: [], temporary: false, keepAudio: true)
    }
    try await until { pending.calls == [original] }
    var completed: [UUID] = []
    library.onCompletion = { completed.append($0) }
    library.cancel(b)
    XCTAssertEqual(completed, [b])
    library.delete(a)
    try await until { pending.calls == [original, third] }
    pending.deliver("deleted")
    pending.deliver("third")
    try await until { library.entries.first?.state == .ready }
    XCTAssertEqual(completed, [b, c])
    XCTAssertEqual(library.entries.map(\.id), [c, b])
    XCTAssertEqual(library.entries.map(\.text), ["third", ""])
    XCTAssertEqual(library.entries.last?.state, .cancelled)
    XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "source")
    library.shutdown()
    let restored = Library(root: root)
    XCTAssertEqual(restored.entries.map(\.state), [.ready, .cancelled])
  }

  @MainActor
  func testDictationsPassWaitingFilesWithoutInterruptingRunningFile() async throws {
    let pending = PendingTranscriptions()
    let library = Library(root: root) { url, _ in await pending.read(url) }
    let first = try makeFile("first.wav")
    let file = try makeFile("waiting.wav")
    let saved = try makeFile("saved.wav")
    let temporary = try makeFile("temporary.wav")
    let jobs: [(URL, EntryKind)] = [
      (first, .file), (file, .file), (saved, .dictation), (temporary, .dictation),
    ]
    for (url, kind) in jobs {
      library.enqueue(
        id: UUID(), url: url, kind: kind, plan: plan, warnings: [],
        temporary: url == temporary, keepAudio: true)
    }
    for (index, url) in [first, saved, temporary, file].enumerated() {
      try await until { pending.calls.count > index }
      XCTAssertEqual(pending.calls[index], url)
      XCTAssertEqual(library.entries.filter { $0.state == .processing }.map(\.audio), [url])
      pending.deliver(url.lastPathComponent)
    }
    try await until { library.entries.allSatisfy { $0.state == .ready } }
    XCTAssertEqual(library.entries.last?.text, "first.wav")
  }

  @MainActor
  func testFailedRetryPreservesCurrentEditAndReportsOnlyActualRevisions() async throws {
    let source = try makeFile("source.wav")
    let id = UUID()
    let library = Library(root: root) { _, _ in "Draft" }
    var revisions: [String] = []
    var completions: [JobState] = []
    library.onEdit = { [weak library] changed in
      XCTAssertEqual(changed, id)
      if let text = library?.entries.first?.text { revisions.append(text) }
    }
    library.onCompletion = { [weak library] completed in
      XCTAssertEqual(completed, id)
      if let state = library?.entries.first?.state { completions.append(state) }
    }
    library.enqueue(
      id: id, url: source, kind: .file, plan: plan, warnings: [], temporary: false, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    library.retry(id, plan: plan)
    try await until { library.entries.first?.state == .ready }
    library.edit(id, text: "Correction")
    library.edit(id, text: "Correction")
    XCTAssertEqual(revisions, ["Draft", "Correction"])
    XCTAssertTrue(library.flush())
    XCTAssertEqual(Library(root: root).entries.first?.text, "Correction")

    try files.removeItem(at: source)
    library.retry(id, plan: plan)
    try await until { library.entries.first?.state == .failed }
    XCTAssertEqual(completions, [.ready, .ready, .failed])
    XCTAssertEqual(revisions, ["Draft", "Correction"])
    XCTAssertEqual(library.entries.first?.audio, source)
    let export = sandbox.appendingPathComponent("corrected.txt")
    try library.export(id, to: export)
    XCTAssertEqual(try String(contentsOf: export, encoding: .utf8), "Correction")

    let replacement = try makeFile("found.wav")
    library.locate(id, url: replacement)
    library.retry(id, plan: plan)
    try await until { library.entries.first?.state == .ready }
    XCTAssertEqual(revisions, ["Draft", "Correction", "Draft"])
    XCTAssertEqual(library.entries.first?.previousText, "Correction")
    library.delete(id)
    XCTAssertTrue(files.fileExists(atPath: replacement.path))
  }

  @MainActor
  func testRetryOfSameIDIgnoresCancelledGenerationAndKeepsEdits() async throws {
    let pending = PendingTranscriptions()
    let library = Library(root: root) { url, _ in await pending.read(url) }
    let id = UUID()
    library.enqueue(
      id: id, url: try makeFile("voice.wav"), kind: .file, plan: plan,
      warnings: [], temporary: false, keepAudio: true)
    try await until { pending.calls.count == 1 }
    library.cancel(id)
    library.retry(id, plan: plan)
    try await until { pending.calls.count == 2 }
    pending.deliver("stale")
    pending.deliver("fresh")
    try await until { library.entries.first?.state == .ready }
    XCTAssertEqual(library.entries.first?.text, "fresh")
    library.edit(id, text: "My correction\n日本語")
    library.retry(id, plan: plan)
    try await until { pending.calls.count == 3 }
    XCTAssertEqual(library.entries.first?.text, "My correction\n日本語")
    pending.deliver("another version")
    try await until { library.entries.first?.state == .ready }
    library.shutdown()
    let restored = Library(root: root)
    XCTAssertEqual(restored.entries.first?.text, "another version")
    XCTAssertEqual(restored.entries.first?.previousText, "My correction\n日本語")
    restored.shutdown()
    let repeated = Library(root: root) { _, _ in "third version" }
    repeated.retry(id, plan: plan)
    try await until { repeated.entries.first?.state == .ready }
    XCTAssertEqual(repeated.entries.first?.previousText, "My correction\n日本語")
  }

  @MainActor
  func testMissingMediaContinuesQueueAndLocatedFileStaysExternal() async throws {
    let library = Library(root: root) { url, _ in url.lastPathComponent }
    let id = UUID()
    let second = UUID()
    let original = root.appendingPathComponent("Meetings/\(id.uuidString)/recording.wav")
    library.enqueue(
      id: id, url: original, kind: .meeting, plan: plan, warnings: ["Gap"],
      temporary: false, keepAudio: true)
    library.enqueue(
      id: second, url: try makeFile("next.wav"), kind: .file, plan: plan,
      warnings: [], temporary: false, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    XCTAssertEqual(library.entries.last?.state, .failed)
    XCTAssertNotNil(library.entries.last?.error)
    let located = try makeFile("found.wav")
    library.locate(id, url: located)
    library.retry(id, plan: plan)
    try await until { library.entries.last?.state == .ready }
    XCTAssertEqual(library.entries.last?.text, "found.wav")
    XCTAssertEqual(library.entries.last?.warnings, ["Gap"])
    library.delete(id)
    XCTAssertEqual(try String(contentsOf: located, encoding: .utf8), "source")
  }

  @MainActor
  func testTextOnlyRemovalWaitsForSuccessAcrossRelaunch() async throws {
    let id = UUID()
    let audio = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    _ = try makeFile("Library/Meetings/\(id.uuidString)/capture.json")
    _ = try makeFile("Library/Meetings/\(id.uuidString)/session.json")
    let library = Library(root: root) { _, _ in throw CocoaError(.fileReadCorruptFile) }
    library.enqueue(
      id: id, url: audio, kind: .dictation, plan: plan, warnings: [], temporary: false,
      keepAudio: false)
    try await until { library.entries.first?.state == .failed }
    XCTAssertTrue(files.fileExists(atPath: audio.path))
    library.shutdown()
    let restored = Library(root: root) { _, _ in "Recovered" }
    restored.retry(id, plan: plan)
    try await until { restored.entries.first?.state == .ready }
    XCTAssertNil(restored.entries.first?.audio)
    XCTAssertFalse(files.fileExists(atPath: audio.deletingLastPathComponent().path))
    XCTAssertEqual(Library(root: root).entries.first?.text, "Recovered")
  }

  @MainActor
  func testSavingOneDictationPersistsEditsAndOnlyRequestedAudio() async throws {
    let library = Library(root: root) { _, _ in "original" }
    let audioID = UUID()
    for id in [audioID, UUID()] {
      let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
      library.enqueue(
        id: id, url: clip, kind: .dictation, plan: plan, warnings: [],
        temporary: true, keepAudio: true)
      try await until { library.entries.first?.state == .ready }
      library.edit(id, text: "edited")
      library.saveDictation(id, keepAudio: id == audioID)
      XCTAssertFalse(files.fileExists(atPath: clip.path))
    }
    library.shutdown()
    let reopened = Library(root: root)
    XCTAssertEqual(reopened.entries.map(\.text), ["edited", "edited"])
    XCTAssertNil(reopened.entries.first?.audio)
    let audio = try XCTUnwrap(reopened.entries.last?.audio)
    XCTAssertEqual(try String(contentsOf: audio, encoding: .utf8), "source")
    reopened.delete(audioID)
    XCTAssertFalse(files.fileExists(atPath: audio.path))
  }

  @MainActor
  func testLocateSameFilePromotesManagedAudioAndReplacementStaysExternal() async throws {
    let library = Library(root: root) { _, _ in "Transcript" }
    let replacement = try makeFile("found.wav")
    let same = UUID()
    let different = UUID()
    for id in [same, different] {
      let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
      library.enqueue(
        id: id, url: clip, kind: .dictation, plan: plan, warnings: [],
        temporary: true, keepAudio: true)
      try await until { library.entries.first?.state == .ready }
      XCTAssertTrue(
        library.locate(id, url: id == same ? clip.resolvingSymlinksInPath() : replacement))
      XCTAssertTrue(files.fileExists(atPath: clip.path))
      library.saveDictation(id, keepAudio: true)
      XCTAssertFalse(files.fileExists(atPath: clip.path))
    }
    library.shutdown()
    let restored = Library(root: root)
    let kept = try XCTUnwrap(restored.entries.first { $0.id == same }?.audio)
    XCTAssertEqual(
      kept.path, root.appendingPathComponent("Meetings/\(same.uuidString)/recording.wav").path)
    XCTAssertEqual(try Data(contentsOf: kept), Data("source".utf8))
    XCTAssertEqual(
      restored.entries.first { $0.id == different }?.audio, replacement.resolvingSymlinksInPath())
    XCTAssertTrue(restored.locate(same, url: kept))
    restored.delete(same)
    restored.delete(different)
    XCTAssertFalse(files.fileExists(atPath: kept.path))
    XCTAssertEqual(try Data(contentsOf: replacement), Data("source".utf8))
  }

  @MainActor
  func testReplacementDoesNotBypassTextOnlyRetentionOrClaimAnotherSession() async throws {
    let id = UUID()
    let original = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let other = try makeFile("Library/Meetings/\(UUID().uuidString)/recording.wav")
    let replacement = try makeFile("replacement.wav")
    let library = Library(root: root) { _, _ in throw CocoaError(.fileReadCorruptFile) }
    library.enqueue(
      id: id, url: original, kind: .dictation, plan: plan, warnings: [],
      temporary: false, keepAudio: false)
    try await until { library.entries.first?.state == .failed }
    XCTAssertFalse(library.locate(id, url: other))
    XCTAssertEqual(library.entries.first?.audio, original)
    XCTAssertTrue(library.locate(id, url: replacement))
    XCTAssertFalse(files.fileExists(atPath: original.path))
    library.retry(id, plan: plan)
    try await until { library.entries.first?.state == .failed }
    XCTAssertFalse(try XCTUnwrap(library.entries.first).hasTranscript)
    XCTAssertNotNil(library.entries.first?.audio)
    library.shutdown()
    let restored = Library(root: root) { _, _ in "Found" }
    restored.retry(id, plan: plan)
    try await until { restored.entries.first?.state == .ready }
    XCTAssertNil(restored.entries.first?.audio)
    restored.delete(id)
    XCTAssertTrue(files.fileExists(atPath: replacement.path))
    XCTAssertTrue(files.fileExists(atPath: other.path))
  }

  @MainActor
  func testFailedLocateCommitLeavesManagedAudioAndOwnershipIntact() async throws {
    let id = UUID()
    let original = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let replacement = try makeFile("replacement.wav")
    let library = Library(root: root) { _, _ in "Original" }
    library.enqueue(
      id: id, url: original, kind: .meeting, plan: plan, warnings: [],
      temporary: false, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    let index = root.appendingPathComponent("Library.sqlite")
    let displaced = root.appendingPathComponent("displaced.sqlite")
    try files.moveItem(at: index, to: displaced)
    XCTAssertFalse(library.locate(id, url: replacement))
    XCTAssertNotNil(library.problem)
    XCTAssertEqual(library.entries.first?.audio, original)
    XCTAssertTrue(files.fileExists(atPath: original.path))
    try files.moveItem(at: displaced, to: index)
    library.delete(id)
    XCTAssertFalse(files.fileExists(atPath: original.path))
    XCTAssertTrue(files.fileExists(atPath: replacement.path))
  }

  @MainActor
  func testClearedDraftSurvivesFailedAndCancelledRetriesAndSave() async throws {
    let library = Library(root: root) { _, _ in "Draft" }
    for cancel in [false, true] {
      let id = UUID()
      let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
      library.enqueue(
        id: id, url: clip, kind: .dictation, plan: plan, warnings: [],
        temporary: true, keepAudio: true)
      try await until { library.entries.first?.state == .ready }
      try files.removeItem(at: clip)
      library.retry(id, plan: plan)
      if cancel { library.cancel(id) }
      try await until { library.entries.first?.state == (cancel ? .cancelled : .failed) }
      library.edit(id, text: "")
      XCTAssertTrue(try XCTUnwrap(library.entries.first).hasTranscript)
      library.saveDictation(id, keepAudio: false)
      XCTAssertEqual(library.entries.first?.temporary, false)
    }
    library.shutdown()
    let restored = Library(root: root)
    XCTAssertEqual(Set(restored.entries.map(\.state)), [.cancelled, .failed])
    for entry in restored.entries {
      XCTAssertTrue(entry.hasTranscript)
      XCTAssertEqual(entry.text, "")
      XCTAssertNil(entry.audio)
      restored.edit(entry.id, text: "Replacement")
    }
    restored.shutdown()
    XCTAssertEqual(Library(root: root).entries.map(\.text), ["Replacement", "Replacement"])
  }

  @MainActor
  func testCrashRecoveryPreservesUnfinishedSessionsUntilConfirmedDiscard() async throws {
    let temporary = root.appendingPathComponent("Temporary")
    let meetings = root.appendingPathComponent("Meetings")
    let unfinished = temporary.appendingPathComponent(UUID().uuidString)
    let meeting = meetings.appendingPathComponent(UUID().uuidString)
    try Session(meeting: false, plan: plan, saveDictations: false, keepDictationAudio: false)
      .prepare(unfinished)
    try Session(meeting: true, plan: plan, saveDictations: false, keepDictationAudio: false)
      .prepare(meeting)
    let track = unfinished.appendingPathComponent("mic.s16le")
    try Data("samples".utf8).write(to: track)
    let library = Library(root: root) { _, _ in "Done" }
    let id = UUID()
    let completed = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
    library.enqueue(
      id: id, url: completed, kind: .dictation, plan: plan, warnings: [],
      temporary: true, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    // No shutdown: the old process never confirmed a discard.
    let restored = Library(root: root)
    XCTAssertFalse(files.fileExists(atPath: completed.path))
    XCTAssertEqual(
      try Session.interrupted(in: temporary, excluding: []).map(\.path), [unfinished.path])
    XCTAssertEqual(try Data(contentsOf: track), Data("samples".utf8))
    let recoveries = try restored.temporaryRecoveries(excluding: [])
    XCTAssertTrue(restored.discardTemporaryAudio(interrupted: recoveries + [meeting]))
    XCTAssertFalse(files.fileExists(atPath: unfinished.path))
    let another = try makeFile("Library/Temporary/\(UUID().uuidString)/system.s16le")
    restored.shutdown()
    XCTAssertTrue(files.fileExists(atPath: another.path))
    XCTAssertEqual(try Session.interrupted(in: meetings, excluding: []).map(\.path), [meeting.path])
  }

  @MainActor
  func testDiscardReportsRemovalErrorAndNeverTraversesLinkedSession() throws {
    let library = Library(root: root)
    let temporary = root.appendingPathComponent("Temporary")
    let external = try makeFile("outside/recording.wav")
    try files.createSymbolicLink(
      at: temporary.appendingPathComponent(UUID().uuidString),
      withDestinationURL: external.deletingLastPathComponent())
    let blocked = temporary.appendingPathComponent("\(UUID().uuidString)/recording.wav")
    try files.createDirectory(at: blocked, withIntermediateDirectories: true)
    let interrupted = try library.temporaryRecoveries(excluding: [])
    XCTAssertFalse(library.discardTemporaryAudio(interrupted: interrupted))
    XCTAssertNotNil(library.problem)
    try files.removeItem(at: blocked)
    XCTAssertTrue(library.discardTemporaryAudio(interrupted: interrupted))
    XCTAssertEqual(try Data(contentsOf: external), Data("source".utf8))
  }

  @MainActor
  func testMissingTemporaryAudioStillAllowsTextOnlySave() async throws {
    let library = Library(root: root) { _, _ in "Keep the text" }
    let id = UUID()
    let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
    library.enqueue(
      id: id, url: clip, kind: .dictation, plan: plan, warnings: [],
      temporary: true, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    try files.removeItem(at: clip)
    library.saveDictation(id, keepAudio: true)
    XCTAssertNotNil(library.problem)
    XCTAssertEqual(library.entries.first?.temporary, true)
    library.saveDictation(id, keepAudio: false)
    library.shutdown()
    let saved = try XCTUnwrap(Library(root: root).entries.first)
    XCTAssertEqual(saved.text, "Keep the text")
    XCTAssertNil(saved.audio)
  }

  @MainActor
  func testFailedDictationSavePreservesTemporaryRecording() async throws {
    let library = Library(root: root) { _, _ in "unsaved" }
    let id = UUID()
    let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
    library.enqueue(
      id: id, url: clip, kind: .dictation, plan: plan, warnings: [],
      temporary: true, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    let replacement = try makeFile("replacement.wav")
    try files.moveItem(
      at: root.appendingPathComponent("Library.sqlite"),
      to: root.appendingPathComponent("displaced.sqlite"))
    for url in [clip, replacement] {
      XCTAssertTrue(library.locate(id, url: url))
      let original = library.entries
      for keep in [true, false] {
        library.saveDictation(id, keepAudio: keep)
        XCTAssertNotNil(library.problem)
        XCTAssertEqual(library.entries, original)
        XCTAssertEqual(try String(contentsOf: clip, encoding: .utf8), "source")
        XCTAssertEqual(try String(contentsOf: replacement, encoding: .utf8), "source")
        XCTAssertTrue(
          try Session.interrupted(in: root.appendingPathComponent("Meetings"), excluding: [])
            .isEmpty)
      }
    }
  }

  @MainActor
  func testTemporaryAudioLivesUntilDismissalAndNeverEntersIndex() async throws {
    let library = Library(root: root) { _, _ in "private dictation" }
    let id = UUID()
    let clip = try makeFile("Library/Temporary/\(id.uuidString)/recording.wav")
    library.enqueue(
      id: id, url: clip, kind: .dictation, plan: plan, warnings: [], temporary: true,
      keepAudio: false)
    try await until { library.entries.first?.state == .ready }
    XCTAssertTrue(files.fileExists(atPath: clip.path))
    let alias = sandbox.appendingPathComponent("working")
    try files.createSymbolicLink(at: alias, withDestinationURL: clip.deletingLastPathComponent())
    XCTAssertThrowsError(try library.export(id, to: alias.appendingPathComponent("notes.txt")))
    XCTAssertThrowsError(try library.export(id, to: root.appendingPathComponent("library.json")))
    let saved = try makeFile("other.wav")
    library.enqueue(
      id: UUID(), url: saved, kind: .file, plan: plan, warnings: [], temporary: false,
      keepAudio: true)
    let index = root.appendingPathComponent("Library.sqlite")
    XCTAssertThrowsError(
      try library.export(id, to: root.appendingPathComponent("Library.sqlite-wal")))
    let stored = try LibraryStore(root: root)
    XCTAssertNil(stored.items[id])
    XCTAssertEqual(stored.items.values.map(\.entry.audio), [saved])
    XCTAssertEqual(try files.attributesOfItem(atPath: index.path)[.posixPermissions] as? Int, 0o600)
    XCTAssertEqual(try files.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
    library.delete(id)
    XCTAssertFalse(files.fileExists(atPath: clip.path))
    try await until { library.entries.first?.state == .ready }
    library.shutdown()
    let abandoned = try makeFile("Library/Temporary/abandoned.wav")
    let restored = Library(root: root)
    XCTAssertTrue(files.fileExists(atPath: abandoned.path))
    XCTAssertEqual(restored.entries.map(\.kind), [.file])
  }

  @MainActor
  func testKeptAudioAndExportsSurviveUntilExplicitDeletionOfManagedAudio() async throws {
    let id = UUID()
    let clip = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let library = Library(root: root) { _, _ in "First" }
    library.enqueue(
      id: id, url: clip, kind: .dictation, plan: plan, warnings: [], temporary: false,
      keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    XCTAssertEqual(library.entries.first?.audio, clip)
    library.edit(id, text: "Corrected\nδ")
    let export = clip.deletingLastPathComponent().appendingPathComponent("export.txt")
    try library.export(id, to: export)
    library.edit(id, text: "Later")
    XCTAssertThrowsError(try library.export(id, to: export))
    XCTAssertThrowsError(try library.export(id, to: clip))
    XCTAssertEqual(try String(contentsOf: clip, encoding: .utf8), "source")
    library.shutdown()
    let restored = Library(root: root)
    XCTAssertEqual(restored.entries.first?.text, "Later")
    restored.delete(id)
    XCTAssertFalse(files.fileExists(atPath: clip.path))
    XCTAssertEqual(try String(contentsOf: export, encoding: .utf8), "Corrected\nδ")
    let meetings = root.appendingPathComponent("Meetings")
    XCTAssertTrue(try Session.interrupted(in: meetings, excluding: []).isEmpty)
  }

  @MainActor
  func testDiscardInterruptedSessionKeepsUserExports() throws {
    let library = Library(root: root)
    let folder = "Library/Meetings/\(UUID().uuidString)"
    let track = try makeFile("\(folder)/mic.s16le")
    let export = try makeFile("\(folder)/export.txt")
    XCTAssertTrue(library.removeSession(track.deletingLastPathComponent()))
    XCTAssertFalse(files.fileExists(atPath: track.path))
    XCTAssertEqual(try String(contentsOf: export, encoding: .utf8), "source")
  }

  @MainActor
  func testSymlinkReplacementAndImportedManagedLookingPathCannotDeleteSource() async throws {
    let id = UUID()
    let imported = UUID()
    let clip = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let external = try makeFile("outside/recording.wav")
    let source = try makeFile("Library/Meetings/\(imported.uuidString)/recording.wav")
    let library = Library(root: root) { _, _ in "Words" }
    library.enqueue(
      id: id, url: clip, kind: .meeting, plan: plan, warnings: [], temporary: false, keepAudio: true
    )
    library.enqueue(
      id: imported, url: source, kind: .file, plan: plan, warnings: [], temporary: false,
      keepAudio: false)
    try await until { library.entries.allSatisfy { $0.state == .ready } }
    try files.removeItem(at: clip.deletingLastPathComponent())
    try files.createSymbolicLink(
      at: clip.deletingLastPathComponent(), withDestinationURL: external.deletingLastPathComponent()
    )
    library.delete(id)
    library.delete(imported)
    XCTAssertTrue(files.fileExists(atPath: external.path))
    XCTAssertTrue(files.fileExists(atPath: source.path))
  }

  @MainActor
  func testFailedIndexCommitDoesNotDiscardTextOnlyRecording() async throws {
    let id = UUID()
    let clip = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let pending = PendingTranscriptions()
    let library = Library(root: root) { url, _ in await pending.read(url) }
    library.enqueue(
      id: id, url: clip, kind: .dictation, plan: plan, warnings: [], temporary: false,
      keepAudio: false)
    try await until { pending.calls.count == 1 }
    let index = root.appendingPathComponent("Library.sqlite")
    try files.moveItem(at: index, to: root.appendingPathComponent("displaced.sqlite"))
    try files.createDirectory(at: index, withIntermediateDirectories: false)
    pending.deliver("Keep this")
    try await until { library.entries.first?.state == .ready }
    XCTAssertNotNil(library.problem)
    XCTAssertTrue(files.fileExists(atPath: clip.path))
    XCTAssertEqual(library.entries.first?.text, "Keep this")
    XCTAssertFalse(library.flush())
  }

  @MainActor
  func testLegacyImportIsAtomicAndCannotResurrectDeletedItems() throws {
    struct Legacy: Encodable {
      let entries: [LibraryEntry]
      let managed: [UUID]
      let textOnly: [UUID]
      let edited: [UUID]
    }
    let id = UUID()
    let audio = try makeFile("Library/Meetings/\(id.uuidString)/recording.wav")
    let item = LibraryEntry(
      id: id, title: "Meeting", date: .now, kind: .meeting, state: .ready,
      audio: audio, text: "Corrected 日本語", warnings: ["Gap"], plan: plan, previousText: "Draft",
      temporary: false)
    let legacy = root.appendingPathComponent("library.json")
    func write(_ entries: [LibraryEntry]) throws {
      try JSONEncoder().encode(Legacy(entries: entries, managed: [id], textOnly: [], edited: [id]))
        .write(to: legacy)
    }
    try write([item, item])
    XCTAssertThrowsError(try LibraryStore(root: root))
    try write([item])
    let library = Library(root: root)
    XCTAssertEqual(library.entries, [item])
    XCTAssertTrue(try XCTUnwrap(LibraryStore(root: root).items[id]).edited)
    library.delete(id)
    XCTAssertFalse(files.fileExists(atPath: audio.path))
    library.shutdown()
    XCTAssertTrue(Library(root: root).entries.isEmpty)
    XCTAssertTrue(files.fileExists(atPath: legacy.path))
  }

  @MainActor
  func testPrivateMirrorRoundTripProtectsLocalAudioAndPendingWork() throws {
    let first = sandbox.appendingPathComponent("First")
    let second = sandbox.appendingPathComponent("Second")
    let clip = try makeFile("First/secret.wav")
    try files.createDirectory(at: second, withIntermediateDirectories: true)
    let a = try LibraryStore(root: first)
    let b = try LibraryStore(root: second)
    let mirror = try RecordStore(
      url: sandbox.appendingPathComponent("Mirror.sqlite"), entity: "Transcript")
    let id = UUID()
    let privatePlan = VoxPlan(
      language: "en", engine: "tinyasr", downloadBytes: 123,
      cached: true, note: "local only", replay: ["private flags"])
    var item = LibraryEntry(
      id: id, title: "Meeting", date: .now, kind: .meeting, state: .ready,
      audio: clip, text: "First", warnings: ["local warning"], plan: privatePlan,
      previousText: "private draft", temporary: false)
    var transient = item
    transient.id = UUID()
    transient.temporary = true
    var failed = item
    failed.id = UUID()
    failed.state = .failed
    failed.text = ""
    failed.previousText = nil
    try a.save([item, transient, failed], managed: [id], textOnly: [], edited: [], syncing: true)
    XCTAssertTrue(try a.reconcile(with: mirror).isEmpty)
    XCTAssertEqual(Set(mirror.ids), [id])
    let data = try XCTUnwrap(mirror.record(id)?.payload)
    let fields = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    XCTAssertEqual(Set(fields.keys), ["title", "date", "kind", "text", "language", "engine"])
    XCTAssertEqual(try b.reconcile(with: mirror), [id])
    var remote = try XCTUnwrap(b.items[id]?.entry)
    XCTAssertNil(remote.audio)
    XCTAssertNil(remote.previousText)
    XCTAssertEqual(remote.text, "First")
    remote.text = "Revised"
    try b.save([remote], managed: [], textOnly: [], edited: [id], syncing: true)
    _ = try b.reconcile(with: mirror)
    item.state = .processing
    try a.save([item, failed], managed: [id], textOnly: [], edited: [], syncing: true)
    XCTAssertTrue(try a.reconcile(with: mirror).isEmpty)
    XCTAssertEqual(a.items[id]?.entry.text, "First")
    item.state = .ready
    item.text = "Final"
    try a.save([item, failed], managed: [id], textOnly: [], edited: [id], syncing: true)
    _ = try a.reconcile(with: mirror)
    XCTAssertEqual(try b.reconcile(with: mirror), [id])
    XCTAssertEqual(b.items[id]?.entry.previousText, "Revised")
    XCTAssertEqual(b.items[id]?.entry.text, "Final")
    try b.save([], managed: [], textOnly: [], edited: [], syncing: true)
    _ = try b.reconcile(with: mirror)
    XCTAssertNil(mirror.record(id)?.payload)
    XCTAssertEqual(try a.reconcile(with: mirror), [id])
    XCTAssertEqual(a.items[id]?.entry.audio, clip)
    XCTAssertEqual(a.items[id]?.entry.text, "")
    XCTAssertTrue(files.fileExists(atPath: clip.path))
    XCTAssertTrue(try LibraryStore(root: second).reconcile(with: mirror).isEmpty)
  }

  @MainActor
  func testUnreadableIndexIsNotReplacedOnShutdown() throws {
    let index = try makeFile("Library/library.json")
    let legacyAudio = try makeFile("Library/Temporary/\(UUID().uuidString)/recording.wav")
    let library = Library(root: root) { _, _ in "Unsaved" }
    XCTAssertTrue(try library.temporaryRecoveries(excluding: []).isEmpty)
    XCTAssertNotNil(library.problem)
    XCTAssertTrue(library.flush())
    library.enqueue(
      id: UUID(), url: try makeFile("file.wav"), kind: .file, plan: plan,
      warnings: [], temporary: false, keepAudio: true)
    XCTAssertFalse(library.flush())
    library.shutdown()
    XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), "source")
    XCTAssertEqual(try Data(contentsOf: legacyAudio), Data("source".utf8))
  }

  func testInvalidReplayCannotAddOutputFlags() async throws {
    let input = try makeFile("input.wav")
    let destination = sandbox.appendingPathComponent("unexpected.txt")
    let invalid = VoxPlan(
      language: "en", engine: "tinyasr", downloadBytes: 0, cached: true,
      note: nil, replay: plan.replay + ["-o", destination.path])
    do {
      _ = try await VoxCLI.transcribe(input, plan: invalid)
      XCTFail("Unexpectedly accepted an output flag in the model choice")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("model choice"))
    }
    XCTAssertFalse(files.fileExists(atPath: destination.path))
  }

  @MainActor
  func testShutdownRequeuesInterruptedWorkWithoutLosingEdits() async throws {
    let library = Library(root: root) { _, _ in "First" }
    let id = UUID()
    library.enqueue(
      id: id, url: try makeFile("source.wav"), kind: .file, plan: plan,
      warnings: [], temporary: false, keepAudio: true)
    try await until { library.entries.first?.state == .ready }
    library.edit(id, text: "Correction")
    library.retry(id, plan: plan)
    library.shutdown()
    let restored = Library(root: root) { _, _ in "Second" }
    try await until { restored.entries.first?.state == .ready }
    XCTAssertEqual(restored.entries.first?.text, "Second")
    XCTAssertEqual(restored.entries.first?.previousText, "Correction")
  }
}
