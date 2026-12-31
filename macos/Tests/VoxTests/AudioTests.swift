import AVFoundation
import XCTest

@testable import Vox

final class AudioTests: XCTestCase {
  private func folder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func pcm(_ level: Float, frames: Int = 1600) throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = buffer.frameCapacity
    try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: level, count: frames)
    return buffer
  }

  private func samples(_ result: AudioResult) throws -> [Float] {
    let file = try AVAudioFile(forReading: result.url)
    XCTAssertEqual(file.processingFormat.sampleRate, 16000)
    XCTAssertEqual(file.processingFormat.channelCount, 1)
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let data = try XCTUnwrap(buffer.floatChannelData?[0])
    return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
  }

  func testMicrophoneConsentContinuesOnlyForAnApprovedTake() async throws {
    let input = AudioEndpoint(id: "input", name: "Headset")
    let mic = AudioSelection(source: .mic, microphone: input, output: nil, followsDefault: true)
    let system = AudioSelection(
      source: .system, microphone: nil, output: input, followsDefault: true)
    var requests = 0
    try await system.authorizeMicrophone {
      requests += 1
      return false
    }
    XCTAssertEqual(requests, 0)
    try await mic.authorizeMicrophone {
      requests += 1
      return true
    }
    XCTAssertEqual(requests, 1)
    do {
      try await mic.authorizeMicrophone { false }
      XCTFail("Denied microphone access must stop capture")
    } catch is CaptureError {}

    let cancelled = Task {
      try await mic.authorizeMicrophone {
        withUnsafeCurrentTask { $0?.cancel() }
        return true
      }
    }
    do {
      try await cancelled.value
      XCTFail("A late grant must not restart a stopped take")
    } catch is CancellationError {}
  }

  func testChangedDefaultsAfterPromptRequireFreshConsent() throws {
    let mic = AudioEndpoint(id: "a", name: "Headset")
    let other = AudioEndpoint(id: "b", name: "Headset")
    let approved = AudioSelection(
      source: .both, microphone: mic, output: other, followsDefault: true)
    try approved.validate(current: approved)
    XCTAssertThrowsError(
      try approved.validate(
        current: AudioSelection(
          source: .both, microphone: other,
          output: other, followsDefault: true)))
    XCTAssertThrowsError(
      try approved.validate(
        current: AudioSelection(
          source: .both, microphone: mic,
          output: mic, followsDefault: true)))
  }

  func testLosingOneThenBothKeepsContinuousHealthyAudio() throws {
    let url = folder()
    let journal = try RecordingJournal(directory: url, source: .both)
    journal.resume(at: 10)
    let mic = try pcm(0.25)
    let system = try pcm(0.125)
    journal.append(.mic, buffer: mic, timestamp: 10, arrival: 10.1)
    journal.append(.system, buffer: system, timestamp: 10.05, arrival: 10.15)
    journal.lose(.system, reason: "Disconnected")
    XCTAssertFalse(journal.exhausted)
    journal.append(.system, buffer: system, timestamp: 10.15, arrival: 10.25)
    journal.append(.mic, buffer: mic, timestamp: 10.1, arrival: 10.2)
    journal.append(.mic, buffer: mic, timestamp: 10.2, arrival: 10.3)
    let status = journal.status(at: 10.3)
    XCTAssertEqual(status.systemStatus, "Disconnected")
    XCTAssertEqual(status.systemLostAt, "00:00")
    XCTAssertNil(status.micLostAt)
    journal.pause(at: 10.3)
    XCTAssertEqual(journal.status(at: 12).systemLostAt, status.systemLostAt)
    journal.resume(at: 12)
    XCTAssertEqual(journal.status(at: 12).systemLostAt, status.systemLostAt)
    XCTAssertGreaterThan(status.micLevel, 0)
    journal.lose(.mic, reason: "Disconnected")
    XCTAssertTrue(journal.exhausted)
    try journal.close(at: 12)
    let result = try RecordingJournal.publish(directory: url)
    XCTAssertTrue(result.warnings.contains { $0.contains("System audio missing from") })
    XCTAssertTrue(result.warnings.contains { $0.contains("Microphone missing from") })
    let sound = try samples(result)
    XCTAssertEqual(sound.count, 4800)
    guard sound.count == 4800 else { return }
    XCTAssertEqual(sound[400], 0.25, accuracy: 0.001)
    XCTAssertEqual(sound[1200], 0.375, accuracy: 0.001)
    XCTAssertEqual(sound[3000], 0.25, accuracy: 0.001)
    XCTAssertEqual(sound[4799], 0.25, accuracy: 0.001)
  }

  func testPauseExcludesWallTimeAndLateBuffers() throws {
    let url = folder()
    let journal = try RecordingJournal(directory: url, source: .mic)
    journal.resume(at: 100)
    journal.append(.mic, buffer: try pcm(0.5), timestamp: 100, arrival: 100.1)
    journal.pause(at: 100.1)
    journal.append(.mic, buffer: try pcm(0.9), timestamp: 110, arrival: 110.1)
    XCTAssertEqual(journal.status(at: 200).elapsed, 0.1, accuracy: 0.0001)
    journal.resume(at: 200)
    journal.append(.mic, buffer: try pcm(-0.5), timestamp: 200, arrival: 200.1)
    journal.pause(at: 200.1)
    try journal.close(at: 250)
    let sound = try samples(RecordingJournal.publish(directory: url))
    XCTAssertEqual(sound.count, 3200)
    XCTAssertEqual(sound.first ?? 0, 0.5, accuracy: 0.001)
    XCTAssertEqual(sound.last ?? 0, -0.5, accuracy: 0.001)
  }

  func testEmptyCaptureIsNotARecoverableSaveFailure() throws {
    let url = folder()
    let journal = try RecordingJournal(directory: url, source: .both)
    journal.resume(at: 0)
    try journal.close(at: 2)
    XCTAssertThrowsError(try RecordingJournal.publish(directory: url)) { error in
      XCTAssertTrue(error is NoAudioSamples)
    }
  }

  func testSilentSamplesAreNotAStalledSource() throws {
    let journal = try RecordingJournal(directory: folder(), source: .both)
    journal.resume(at: 0)
    journal.append(.mic, buffer: try pcm(0), timestamp: 5, arrival: 5.1)
    let status = journal.status(at: 5.1)
    XCTAssertEqual(status.micStatus, "Silent")
    XCTAssertTrue(journal.active(.mic))
    XCTAssertFalse(journal.active(.system))
    XCTAssertTrue(status.systemStatus.contains("No data"))
    XCTAssertTrue(journal.status(at: 6).micStatus.contains("Stalled"))
    _ = journal.status(at: 11)
    XCTAssertTrue(journal.exhausted)
  }

  func testInterruptedCaptureRecoversSparseGapWithoutFinalHeader() async throws {
    let url = folder()
    do {
      let journal = try RecordingJournal(directory: url, source: .mic)
      journal.resume(at: 2)
      journal.append(.mic, buffer: try pcm(0.4), timestamp: 2, arrival: 2.1)
      journal.append(.mic, buffer: try pcm(-0.4), timestamp: 3, arrival: 3.1)
    }
    let result = try await MacRecorder.recover(directory: url)
    let sound = try samples(result)
    XCTAssertTrue(result.warnings.contains { $0.contains("interrupted") })
    XCTAssertEqual(sound.count, 17600)
    guard sound.count == 17600 else { return }
    XCTAssertEqual(sound.first ?? 0, 0.4, accuracy: 0.001)
    XCTAssertEqual(sound[8000], 0)
    XCTAssertEqual(sound.last ?? 0, -0.4, accuracy: 0.001)
  }

  func testInterruptedSaveRetriesOnceWithoutOverwritingPublishedAudio() async throws {
    let url = folder()
    let journal = try RecordingJournal(directory: url, source: .system)
    journal.resume(at: 1)
    journal.append(.system, buffer: try pcm(0.125), timestamp: 1, arrival: 1.1)
    try journal.close(at: 1.1)
    let stage = url.appendingPathComponent("mix.partial")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    XCTAssertThrowsError(try RecordingJournal.publish(directory: url))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: url.appendingPathComponent("recording.wav").path))
    try FileManager.default.removeItem(at: stage)
    try Data("RIFF".utf8).write(to: stage)
    let result = try await MacRecorder.recover(directory: url)
    let audio = try samples(result)
    XCTAssertEqual(audio.count, 1600)
    XCTAssertEqual(audio.last ?? 0, 0.125, accuracy: 0.001)
    let repeated = try await MacRecorder.recover(directory: url)
    XCTAssertEqual(repeated.url, result.url)
    XCTAssertEqual(try samples(repeated), audio)
    let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
    XCTAssertEqual(files.filter { $0.hasSuffix(".wav") }, ["recording.wav"])
    XCTAssertFalse(files.contains("mix.partial"))
    XCTAssertFalse(files.contains("system.s16le"))
  }
}
