import Combine
import Foundation
import XCTest

@testable import Vox

private func testPlan(_ language: String, cached: Bool = true) -> VoxPlan {
  VoxPlan(
    language: language, engine: "nano", downloadBytes: cached ? 0 : 100,
    cached: cached, note: nil, replay: ["-l", language, "-m", "nano"])
}

@MainActor
private final class PromptRecorder: SessionRecorder {
  var onStatus: ((AudioStatus) -> Void)?
  var onExhausted: (() -> Void)?

  static func microphones() -> [AudioEndpoint] {
    [AudioEndpoint(id: "one", name: "First"), AudioEndpoint(id: "two", name: "Second")]
  }

  static func selection(source: AudioSource, microphoneID: String) throws -> AudioSelection {
    let mic = microphones().first { microphoneID.isEmpty || $0.id == microphoneID }
    return AudioSelection(
      source: source, microphone: source == .system ? nil : mic,
      output: source == .mic ? nil : AudioEndpoint(id: "out", name: "Output"),
      followsDefault: microphoneID.isEmpty)
  }

  func start(_ selection: AudioSelection, directory: URL) async throws {
    onStatus?(AudioStatus(micStatus: selection.source.rawValue))
    try await Task.sleep(for: .seconds(30))
    XCTFail("An interrupted permission request must not complete")
  }

  func pause() async throws { XCTFail("Unexpected pause") }
  func resume() async throws { XCTFail("Unexpected resume") }
  func stop() async throws -> AudioResult {
    XCTFail("No audio opened during the permission prompt")
    throw CancellationError()
  }
  func cancel() async { onStatus?(AudioStatus(micStatus: "closed")) }
}

final class SessionTests: XCTestCase {
  private func libraryEntry(
    title: String, text: String = "", state: JobState = .ready,
    previousText: String? = nil, temporary: Bool = false
  ) -> LibraryEntry {
    LibraryEntry(
      id: UUID(), title: title, date: Date(timeIntervalSince1970: 1), kind: .dictation,
      state: state, audio: nil, text: text, error: nil, warnings: [], plan: testPlan("en"),
      previousText: previousText, temporary: temporary, retainedTranscript: nil)
  }

  func testLibrarySearchCountsOnlyRealMatchesNotPinnedEdits() {
    let pinned = libraryEntry(title: "Edited", text: "Changed")
    let match = libraryEntry(title: "Other", previousText: "Earlier needle")
    let temporary = libraryEntry(title: "needle", temporary: true)
    let results = LibraryResults(
      entries: [pinned, match, temporary], filter: .all, query: "needle",
      selectedID: pinned.id, unavailable: [])
    XCTAssertEqual(results.count, 1)
    XCTAssertEqual(results.firstMatch, match.id)
    XCTAssertEqual(results.pinnedID, pinned.id)
    XCTAssertEqual(results.visible.map(\.id), [pinned.id, match.id])

    let noMatches = LibraryResults(
      entries: [pinned], filter: .all, query: "needle",
      selectedID: pinned.id, unavailable: [])
    XCTAssertEqual(noMatches.count, 0)
    XCTAssertNil(noMatches.firstMatch)
    XCTAssertEqual(noMatches.pinnedID, pinned.id)
    XCTAssertEqual(noMatches.visible.map(\.id), [pinned.id])
  }

  func testAttentionKeepsSelectedRetryWithoutCountingItAfterResolution() {
    var retry = libraryEntry(title: "Retry", state: .failed)
    let other = libraryEntry(title: "Other", state: .failed)
    for state in [JobState.failed, .queued, .processing, .ready] {
      retry.state = state
      let results = LibraryResults(
        entries: [retry, other], filter: .attention, query: "",
        selectedID: retry.id, unavailable: [])
      XCTAssertEqual(results.visible.map(\.id), [retry.id, other.id])
      XCTAssertEqual(results.count, state == .failed ? 2 : 1)
      XCTAssertEqual(results.pinnedID, state == .failed ? nil : retry.id)
      XCTAssertEqual(results.firstMatch, state == .failed ? retry.id : other.id)
    }
    let navigated = LibraryResults(
      entries: [retry, other], filter: .attention, query: "",
      selectedID: other.id, unavailable: [])
    XCTAssertEqual(navigated.visible.map(\.id), [other.id])
    XCTAssertNil(navigated.pinnedID)
  }

  @MainActor
  private func makeModel(
    resolve: @escaping (String, VoxMode, Bool) async throws -> VoxPlan = {
      language, _, _ in testPlan(language)
    }
  ) throws -> AppModel {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      suite, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock {
      UserDefaults.standard.removePersistentDomain(forName: suite)
      try FileManager.default.removeItem(at: root)
    }
    return AppModel(
      root: root, defaults: defaults, recorderType: PromptRecorder.self, resolve: resolve)
  }

  @MainActor
  private func prepare(_ model: AppModel) async {
    model.prepareMeeting()
    let ready = expectation(description: "Plan ready")
    let observation = model.$plan.compactMap { $0 }.first().sink { _ in ready.fulfill() }
    model.mode = .fast
    await fulfillment(of: [ready], timeout: 2)
    observation.cancel()
  }

  @MainActor
  func testInterruptionDuringPromptClosesOnlyTakeAndNeverOpensSystemAudio() async throws {
    let model = try makeModel()
    defer { model.shutdown() }
    await prepare(model)
    model.source = .both
    let prompt = expectation(description: "Waiting for microphone access")
    let closed = expectation(description: "Recorder closed")
    let observation = model.$audio.filter { $0.micStatus == "mic" }.first().sink { _ in
      prompt.fulfill()
    }
    var presentations = 0
    model.presentRecorder = {
      presentations += 1
      return true
    }
    model.onStopped = { saved in
      XCTAssertFalse(saved)
      closed.fulfill()
    }
    model.startDictation()
    await fulfillment(of: [prompt], timeout: 2)
    observation.cancel()
    model.startDictation()
    XCTAssertEqual(presentations, 2)
    XCTAssertEqual(model.phase, .starting)
    XCTAssertFalse(model.canCopyLast)
    model.interrupted()
    model.stop()
    await fulfillment(of: [closed], timeout: 2)
    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(model.audio.micStatus, "closed")
    XCTAssertNil(model.lastDictation)
    XCTAssertTrue(model.library.entries.isEmpty)
    XCTAssertTrue(model.recoveries.isEmpty)
  }

  @MainActor
  func testRecorderPresentationCannotReenterCaptureOrOutliveLock() async throws {
    let model = try makeModel()
    defer { model.shutdown() }
    await prepare(model)
    var shown = 0
    var outcomes: [Bool] = []
    model.onStopped = { outcomes.append($0) }
    model.presentRecorder = { [weak model] in
      shown += 1
      model?.startDictation()
      model?.interrupted()
      return true
    }
    model.startMeeting()
    XCTAssertEqual(shown, 1)
    XCTAssertEqual(outcomes, [false])
    XCTAssertEqual(model.phase, .idle)
    XCTAssertTrue(model.library.entries.isEmpty)
  }

  @MainActor
  func testDeviceChangeOrMissingStripReturnsToVisibleSetup() async throws {
    let model = try makeModel()
    defer { model.shutdown() }
    await prepare(model)
    var windows = 0
    model.presentWindow = { windows += 1 }
    model.presentRecorder = { [weak model] in
      model?.microphoneID = "two"
      return true
    }
    model.startMeeting()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(model.selection?.microphone?.id, "two")
    XCTAssertEqual(model.page, .meeting)
    model.presentRecorder = { false }
    model.startDictation()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(model.page, .dictation)
    XCTAssertEqual(windows, 2)
    XCTAssertNotNil(model.problem)
  }

  @MainActor
  func testLatePlanCannotReplaceNewerLanguage() async throws {
    let waiting = expectation(description: "First request suspended")
    let returned = expectation(description: "Superseded request returned")
    var release: CheckedContinuation<Void, Never>?
    let model = try makeModel { language, _, _ in
      if language == "fr" {
        await withCheckedContinuation { continuation in
          release = continuation
          waiting.fulfill()
        }
        returned.fulfill()
      }
      return testPlan(language)
    }
    defer { model.shutdown() }
    model.language = "fr"
    await fulfillment(of: [waiting], timeout: 2)
    let spanish = expectation(description: "New language ready")
    let observation = model.$plan.filter { $0?.language == "es" }.first().sink { _ in
      spanish.fulfill()
    }
    model.language = "es"
    await fulfillment(of: [spanish], timeout: 2)
    observation.cancel()
    release?.resume()
    await fulfillment(of: [returned], timeout: 2)
    await Task.yield()
    XCTAssertEqual(model.plan?.language, "es")
    XCTAssertNil(model.busy)
    XCTAssertNil(model.problem)
  }

  @MainActor
  func testReleaseDuringFirstRemotePermissionPromptDoesNotStartLater() async throws {
    let model = try makeModel()
    defer { model.shutdown() }
    await prepare(model)
    model.presentRecorder = { true }
    let started = expectation(description: "Permission prompt")
    let observation = model.$audio.first { $0.micStatus == "mic" }.sink { _ in started.fulfill() }
    startRemoteDictation(model)
    await fulfillment(of: [started], timeout: 2)
    observation.cancel()
    let idle = expectation(description: "Recording cancelled")
    let end = model.$phase.first { $0 == .idle }.sink { _ in idle.fulfill() }
    model.stop()
    await fulfillment(of: [idle], timeout: 2)
    end.cancel()
    XCTAssertNil(model.captureID)
    XCTAssertTrue(model.library.entries.isEmpty)
  }

  @MainActor
  func testFilesAwaitModelAndCancelDoesNotRunThemOnNextLanguage() async throws {
    let model = try makeModel { language, _, offline in
      testPlan(language, cached: offline || language == "fr")
    }
    defer { model.shutdown() }
    let file = model.meetingFolder.deletingLastPathComponent().appendingPathComponent("speech.wav")
    model.addFiles([file])
    await prepare(model)
    XCTAssertEqual(model.plan?.cached, false)
    XCTAssertEqual(model.alternative?.cached, true)
    XCTAssertTrue(model.library.entries.isEmpty)
    XCTAssertEqual(model.pendingFiles, [file])
    model.useAlternative()
    XCTAssertTrue(model.library.entries.isEmpty)
    let ready = expectation(description: "Cached selection")
    let observation = model.$plan.filter { $0?.cached == true }.first().sink { _ in ready.fulfill()
    }
    model.language = "fr"
    await fulfillment(of: [ready], timeout: 2)
    observation.cancel()
    XCTAssertTrue(model.library.entries.isEmpty)
    XCTAssertEqual(model.pendingFiles, [file])
    model.transcribePendingFiles()
    XCTAssertEqual(model.library.entries.first?.audio, file)
    XCTAssertEqual(model.library.entries.first?.plan.language, "fr")
    XCTAssertTrue(model.pendingFiles.isEmpty)
  }

  @MainActor
  func testCancelSetupKeepsTheBatchAcrossRecorderNavigation() throws {
    let model = try makeModel()
    defer { model.shutdown() }
    let first = model.meetingFolder.appendingPathComponent("one.wav")
    let second = model.meetingFolder.appendingPathComponent("two.wav")
    model.addFiles([
      first, second, first, try XCTUnwrap(URL(string: "https://example.invalid/song.wav")),
    ])
    let inputError = try XCTUnwrap(model.problem)
    XCTAssertEqual(model.page, .library)
    XCTAssertTrue(model.canCancelWork)
    model.cancelWork()
    model.loadLanguages()
    XCTAssertFalse(model.canCancelWork)
    XCTAssertEqual(model.problem, inputError)
    XCTAssertNotNil(model.setupProblem)
    model.retryModelCheck()
    XCTAssertNil(model.setupProblem)
    XCTAssertEqual(model.problem, inputError)
    model.cancelWork()
    XCTAssertEqual(model.pendingFiles, [first, second])
    XCTAssertTrue(model.library.entries.isEmpty)
    model.removePendingFile(first)
    XCTAssertEqual(model.pendingFiles, [second])
    model.libraryQuery = "notes"
    model.libraryFilter = .files
    model.showRecorder()
    model.show(.library)
    XCTAssertEqual(model.page, .library)
    XCTAssertEqual(model.libraryQuery, "notes")
    XCTAssertEqual(model.libraryFilter, .files)
    XCTAssertTrue(model.reviewingBatch)
    model.showAttention()
    XCTAssertEqual(model.libraryFilter, .attention)
    XCTAssertEqual(model.libraryQuery, "")
    XCTAssertFalse(model.reviewingBatch)
    model.selectedID = UUID()
    model.show(.dictation)
    model.reviewFiles()
    XCTAssertEqual(model.page, .library)
    XCTAssertTrue(model.reviewingBatch)
    XCTAssertNil(model.selectedID)
    XCTAssertEqual(model.pendingFiles, [second])
    model.clearPendingFiles()
    XCTAssertFalse(model.reviewingBatch)
    XCTAssertTrue(model.pendingFiles.isEmpty)
  }

  @MainActor
  func testMeetingScanFailureCannotHideTemporaryAudioAtQuit() throws {
    let model = try makeModel()
    defer { model.shutdown() }
    let files = FileManager.default
    let temporary = model.meetingFolder.deletingLastPathComponent().appendingPathComponent(
      "Temporary")
    let session = temporary.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try Session(
      meeting: false, plan: testPlan("en"), saveDictations: false, keepDictationAudio: false
    )
    .prepare(session)
    try files.createSymbolicLink(at: model.meetingFolder, withDestinationURL: temporary)
    XCTAssertTrue(model.scanRecoveries())
    XCTAssertNotNil(model.problem)
    XCTAssertEqual(model.recoveries.map(\.path), [session.path])
    XCTAssertNotNil(model.temporaryWorkWarning)
    try files.removeItem(at: model.meetingFolder)
    try files.moveItem(at: temporary, to: model.meetingFolder)
    try files.createSymbolicLink(at: temporary, withDestinationURL: model.meetingFolder)
    XCTAssertFalse(model.scanRecoveries())
  }

  func testRetentionSurvivesPreferenceChangesAndRecoveryExcludesIndexedAndLinkedDirectories() throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let indexed = UUID()
    let interrupted = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let saved = Session(
      meeting: false, plan: testPlan("fr"), saveDictations: true, keepDictationAudio: false)
    try saved.prepare(interrupted)
    try saved.prepare(root.appendingPathComponent(indexed.uuidString, isDirectory: true))
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent(UUID().uuidString),
      withDestinationURL: interrupted)
    let pending = try Session.interrupted(in: root, excluding: [indexed])
    XCTAssertEqual(pending.map(\.path), [interrupted.path])
    let recovered = try Session.read(interrupted)
    XCTAssertEqual(recovered.plan.language, "fr")
    XCTAssertFalse(recovered.temporary)
    XCTAssertFalse(recovered.keepAudio)
    XCTAssertEqual(recovered.kind, .dictation)
    let privateTake = Session(
      meeting: false, plan: testPlan("en"), saveDictations: false, keepDictationAudio: true)
    XCTAssertTrue(privateTake.temporary)
    let meeting = Session(
      meeting: true, plan: testPlan("en"), saveDictations: false, keepDictationAudio: false)
    XCTAssertFalse(meeting.temporary)
    XCTAssertTrue(meeting.keepAudio)
  }
}
