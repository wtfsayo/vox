import Combine
import Foundation
import XCTest

@testable import Vox

@MainActor
private final class FileRecorder: SessionRecorder {
  var onStatus: ((AudioStatus) -> Void)?
  var onExhausted: (() -> Void)?
  private var directory: URL?

  static func microphones() -> [AudioEndpoint] { [AudioEndpoint(id: "mic", name: "Input")] }

  static func selection(source: AudioSource, microphoneID: String) throws -> AudioSelection {
    AudioSelection(
      source: source, microphone: source == .system ? nil : microphones().first,
      output: source == .mic ? nil : AudioEndpoint(id: "out", name: "Output"),
      followsDefault: true)
  }

  func start(_ selection: AudioSelection, directory: URL) async throws {
    self.directory = directory
    onStatus?(
      AudioStatus(
        elapsed: 3672, micLevel: 0.25, systemLevel: 0.3, micStatus: "Receiving audio",
        systemStatus: selection.source == .both ? "Disconnected" : "",
        systemLostAt: selection.source == .both ? "03:15" : nil))
  }
  func pause() async throws {}
  func resume() async throws { try Task.checkCancellation() }
  func stop() async throws -> AudioResult {
    let url = try XCTUnwrap(directory).appendingPathComponent("recording.wav")
    try Data([1, 2]).write(to: url)
    return AudioResult(url: url, warnings: [])
  }
  func cancel() async { directory = nil }
}

private actor Drafts {
  private var results: [Result<String, Error>] = []
  private var waiting: CheckedContinuation<String, Error>?

  func next() async throws -> String {
    if !results.isEmpty { return try results.removeFirst().get() }
    return try await withCheckedThrowingContinuation { waiting = $0 }
  }

  func supply(_ result: Result<String, Error>) {
    if let waiting {
      self.waiting = nil
      waiting.resume(with: result)
    } else {
      results.append(result)
    }
  }
}

@MainActor
final class RecordingFlowTests: XCTestCase {
  private func makeModel(_ drafts: Drafts, copy: @escaping (String) -> Bool = { _ in true })
    async throws -> AppModel
  {
    let suite = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      suite, isDirectory: true)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock {
      UserDefaults.standard.removePersistentDomain(forName: suite)
      try FileManager.default.removeItem(at: root)
    }
    let library = Library(root: root) { _, _ in try await drafts.next() }
    let model = AppModel(
      root: root, defaults: defaults, recorderType: FileRecorder.self,
      library: library, writeClipboard: copy
    ) { language, _, _ in
      VoxPlan(
        language: language, engine: "tinyasr", downloadBytes: 0, cached: true,
        note: nil, replay: ["-l", language, "-m", "tinyasr"])
    }
    model.presentRecorder = { true }
    model.prepareMeeting()
    model.show(.dictation)
    model.mode = .fast
    await waitFor(model.$plan, matching: { $0 != nil })
    return model
  }

  private func waitFor<P: Publisher>(
    _ source: P, matching condition: @escaping (P.Output) -> Bool,
    file: StaticString = #filePath, line: UInt = #line
  ) async where P.Failure == Never {
    let reached = expectation(description: "Transition at line \(line)")
    let subscription = source.first(where: condition).sink { _ in reached.fulfill() }
    await fulfillment(of: [reached], timeout: 2)
    subscription.cancel()
  }

  private func dictate(_ model: AppModel) async {
    model.startDictation()
    await waitFor(model.$phase, matching: { $0 == .recording })
    model.stop()
    await waitFor(model.$phase, matching: { $0 == .idle })
  }

  func testDictationCompletionCannotStealMeetingControlsOrActivateEditor() async throws {
    let drafts = Drafts()
    let model = try await makeModel(drafts)
    defer { model.shutdown() }
    var windows = 0
    var hides = 0
    var strips = 0
    model.presentWindow = { windows += 1 }
    model.presentRecorder = {
      strips += 1
      return true
    }
    model.hideRecorder = { hides += 1 }
    await dictate(model)
    XCTAssertEqual(model.lastDictation?.state, .processing)
    XCTAssertFalse(model.canStartDictation)
    XCTAssertEqual(windows, 0)
    model.prepareMeeting()
    model.source = .both
    model.startMeeting()
    await waitFor(model.$phase, matching: { $0 == .recording })
    XCTAssertEqual(model.capturedSource, .both)
    let live = strips
    await drafts.supply(.success("first"))
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    XCTAssertEqual(windows, 1)
    XCTAssertEqual(strips, live)
    XCTAssertEqual(hides, 0)
    XCTAssertTrue(model.isMeeting)
    XCTAssertEqual(model.phase, .recording)
    let meeting = try XCTUnwrap(model.captureID)
    model.showLast()
    XCTAssertEqual(model.page, .meeting)
    model.togglePause()
    await waitFor(model.$phase, matching: { $0 == .paused })
    model.reviewDictation(try XCTUnwrap(model.lastDictation?.id))
    XCTAssertEqual(model.page, .meeting)
    XCTAssertNil(model.reviewRequest)
    XCTAssertEqual(model.audio.systemLostAt, "03:15")
    model.togglePause()
    model.interrupted()
    await drafts.supply(.failure(CaptureError("Decoder unavailable")))
    await waitFor(model.library.$entries, matching: { $0.first?.state == .failed })
    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(model.page, .library)
    XCTAssertEqual(model.library.entries.first?.kind, .meeting)
    XCTAssertEqual(model.selectedID, meeting)
    XCTAssertTrue(model.canReviewLast)
    let saved = try XCTUnwrap(model.library.entries.first?.audio)
    XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
    XCTAssertEqual(model.lastDictation?.text, "first")
    XCTAssertEqual(windows, 1)
  }

  func testDeliveryTracksCurrentRevisionAndFailedReplacementKeepsPreviousTake() async throws {
    let drafts = Drafts()
    var accepts = false
    var copied = ""
    let model = try await makeModel(drafts) {
      copied = $0
      return accepts
    }
    defer { model.shutdown() }
    var windows = 0
    model.presentWindow = { windows += 1 }
    await drafts.supply(.success("draft"))
    await dictate(model)
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    XCTAssertEqual(windows, 0)
    let first = try XCTUnwrap(model.lastDictation)
    XCTAssertFalse(model.copyLast())
    XCTAssertNil(model.delivery)
    XCTAssertEqual(windows, 1)
    XCTAssertFalse(model.canStartDictation)
    accepts = true
    XCTAssertTrue(model.copyLast())
    XCTAssertEqual(model.delivery, .copied)
    XCTAssertTrue(model.canStartDictation)
    model.library.edit(first.id, text: "corrected")
    XCTAssertNil(model.delivery)
    XCTAssertFalse(model.canStartDictation)
    XCTAssertTrue(model.copyLast())
    XCTAssertEqual(copied, "corrected")
    model.library.edit(first.id, text: "final")
    let export = model.meetingFolder.deletingLastPathComponent().appendingPathComponent("final.txt")
    try model.library.export(first.id, to: export)
    model.didExport(first.id)
    XCTAssertEqual(model.delivery, .exported)
    XCTAssertEqual(try String(contentsOf: export, encoding: .utf8), "final")
    XCTAssertTrue(model.canStartDictation)
    await drafts.supply(.failure(CaptureError("No speech")))
    await dictate(model)
    await waitFor(model.library.$entries, matching: { $0.first?.state == .failed })
    XCTAssertEqual(model.previousDictation?.text, "final")
    XCTAssertEqual(model.lastDictation?.text, "")
    XCTAssertFalse(model.canCopyLast)
    let replacement = try XCTUnwrap(model.lastDictation)
    await drafts.supply(.success("replacement"))
    model.library.retry(replacement.id, plan: replacement.plan)
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    XCTAssertNil(model.previousDictation)
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(first.audio).path))
    XCTAssertEqual(model.lastDictation?.text, "replacement")
    XCTAssertFalse(model.canStartDictation)
  }

  func testNewSearchExcludesSelectionButEditingAMatchKeepsTheDraftOpen() async throws {
    let drafts = Drafts()
    let model = try await makeModel(drafts)
    defer { model.shutdown() }
    model.saveDictations = true
    await drafts.supply(.success("Launch on Friday"))
    await dictate(model)
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    let id = try XCTUnwrap(model.lastDictation?.id)
    model.openLibrary(id)
    model.libraryQuery = "friday"
    XCTAssertEqual(model.selectedID, id)
    model.library.edit(id, text: "Launch on Monday")
    XCTAssertEqual(model.selectedID, id)
    model.showRecorder()
    XCTAssertNil(model.selectedID)
    model.openLibrary(id)
    model.libraryQuery = "Tuesday"
    XCTAssertNil(model.selectedID)
    model.libraryQuery = ""
    XCTAssertNil(model.selectedID)
    XCTAssertEqual(model.lastDictation?.text, "Launch on Monday")
    XCTAssertNil(model.temporaryWorkWarning)
  }

  func testNewRecordingPreservesResultAndBatchWhileClearingPresentation() async throws {
    let drafts = Drafts()
    let model = try await makeModel(drafts)
    defer { model.shutdown() }
    await drafts.supply(.success("previous draft"))
    await dictate(model)
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    let previous = try XCTUnwrap(model.lastDictation)
    let file = model.meetingFolder.appendingPathComponent("import.wav")
    model.addFiles([file])
    XCTAssertTrue(model.reviewingBatch)
    model.libraryQuery = "previous"
    model.libraryFilter = .files

    model.newRecording()
    XCTAssertEqual(model.page, .dictation)
    XCTAssertFalse(model.showingNewRecording)
    XCTAssertEqual(model.newRecordingPrompt, previous.id)
    XCTAssertEqual(model.reviewRequest, previous.id)
    XCTAssertFalse(model.reviewingBatch)
    XCTAssertNil(model.selectedID)
    XCTAssertEqual(model.pendingFiles, [file])
    XCTAssertEqual(model.libraryQuery, "previous")
    XCTAssertEqual(model.libraryFilter, .files)
    XCTAssertEqual(model.lastDictation?.id, previous.id)
    XCTAssertEqual(model.lastDictation?.text, "previous draft")
    XCTAssertFalse(model.canStartDictation)
    XCTAssertNil(model.delivery)
    XCTAssertEqual(model.phase, .idle)

    model.startDictation()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertFalse(model.showingNewRecording)
    XCTAssertEqual(model.reviewRequest, previous.id)
    XCTAssertTrue(model.copyLast())
    model.openLibrary(previous.id)
    XCTAssertEqual(model.selectedID, previous.id)
    model.newRecording()
    XCTAssertTrue(model.showingNewRecording)
    XCTAssertNil(model.newRecordingPrompt)
    XCTAssertNil(model.selectedID)
    XCTAssertNil(model.reviewRequest)
    XCTAssertEqual(model.delivery, .copied)

    await drafts.supply(.success("new draft"))
    await dictate(model)
    XCTAssertFalse(model.showingNewRecording)
    XCTAssertNotEqual(model.lastDictation?.id, previous.id)
    await waitFor(model.library.$entries, matching: { $0.contains { $0.text == "new draft" } })
  }

  func testNewRecordingDoesNotInterruptActiveCapture() async throws {
    let drafts = Drafts()
    let model = try await makeModel(drafts)
    defer { model.shutdown() }
    model.prepareMeeting()
    model.startMeeting()
    await waitFor(model.$phase, matching: { $0 == .recording })
    let capture = model.captureID
    model.newRecording()
    XCTAssertEqual(model.page, .meeting)
    XCTAssertEqual(model.phase, .recording)
    XCTAssertEqual(model.captureID, capture)
    XCTAssertTrue(model.isMeeting)
    XCTAssertFalse(model.showingNewRecording)
    await drafts.supply(.success("meeting"))
    model.stop()
    await waitFor(model.$phase, matching: { $0 == .idle })
  }

  func testHiddenResultStaysHiddenAndReviewIsExplicit() async throws {
    let drafts = Drafts()
    let model = try await makeModel(drafts)
    defer { model.shutdown() }
    await dictate(model)
    let id = try XCTUnwrap(model.lastDictation?.id)
    model.hideResult()
    var windows = 0
    model.presentWindow = { windows += 1 }
    model.presentRecorder = {
      XCTFail("A hidden result must stay hidden")
      return false
    }
    await drafts.supply(.success("completed"))
    await waitFor(model.library.$entries, matching: { $0.first?.state == .ready })
    XCTAssertEqual(windows, 0)
    model.reviewDictation(id)
    XCTAssertEqual(windows, 1)
    XCTAssertEqual(model.reviewRequest, id)
    XCTAssertEqual(model.lastDictation?.text, "completed")
  }
}
