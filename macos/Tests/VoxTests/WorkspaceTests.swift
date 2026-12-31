import Foundation
import XCTest

@testable import Vox

final class WorkspaceTests: XCTestCase {
  func testSecondInstanceWaitsForTheLibraryOwnerToExit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let take = root.appendingPathComponent("Temporary/take.wav")
    do {
      let owner = try Workspace(root: root)
      try FileManager.default.createDirectory(
        at: take.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1, 2, 3]).write(to: take)
      defer { withExtendedLifetime(owner) {} }
      XCTAssertThrowsError(try Workspace(root: root)) { XCTAssertTrue($0 is Workspace.InUse) }
    }
    let reopened = try Workspace(root: root)
    XCTAssertEqual(
      try Data(contentsOf: reopened.root.appendingPathComponent("Temporary/take.wav")),
      Data([1, 2, 3]))
  }
}
