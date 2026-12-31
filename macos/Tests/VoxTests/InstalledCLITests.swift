import Foundation
import XCTest

@testable import Vox

final class InstalledCLITests: XCTestCase {
  func testOfflineFileWithSpacesAndInvalidMedia() async throws {
    guard let fixture = ProcessInfo.processInfo.environment["VOX_TEST_AUDIO"] else {
      throw XCTSkip("Set VOX_TEST_AUDIO to the spoken fox sentence and cache English Fast first.")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let speech = directory.appendingPathComponent("Voice note.aiff")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: speech)
    let languages = try await VoxCLI.languages()
    XCTAssertTrue(languages.contains { $0.code == "en" && $0.name == "English" })
    let plan = try await VoxCLI.plan(language: "en", mode: .fast, offline: true)
    XCTAssertTrue(plan.cached)
    XCTAssertEqual(plan.engine, "tinyasr")
    let transcript = try await VoxCLI.transcribe(speech, plan: plan)
    XCTAssertTrue(transcript.localizedCaseInsensitiveContains("fox"))
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("Voice note.txt").path))

    let invalid = directory.appendingPathComponent("Broken.wav")
    try Data("Not an audio file".utf8).write(to: invalid)
    do {
      let text = try await VoxCLI.transcribe(invalid, plan: plan)
      XCTFail("Invalid media returned a transcript: \(text)")
    } catch {
      XCTAssertTrue(
        error.localizedDescription.localizedCaseInsensitiveContains("audio"),
        error.localizedDescription)
    }
  }
}
