import AppKit
import XCTest

@testable import Vox

final class ShortcutTests: XCTestCase {
  @MainActor
  func testExplicitCopyWritesCurrentEditToAnIsolatedPasteboard() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("Previous text", forType: .string)
    XCTAssertTrue(LocalClipboard.write("Edited text", to: board))
    XCTAssertEqual(board.string(forType: .string), "Edited text")
  }

  func testToggleNeedsFreshPressToStopOrRestart() {
    var key = ShortcutPress()
    XCTAssertEqual(key.press(hold: false, idle: true, dictating: false), .start)
    XCTAssertNil(key.press(hold: false, idle: false, dictating: true))
    XCTAssertNil(key.release())
    XCTAssertEqual(key.press(hold: false, idle: false, dictating: true), .stop)
    XCTAssertNil(key.press(hold: false, idle: true, dictating: false))
    XCTAssertNil(key.release())
    XCTAssertEqual(key.press(hold: false, idle: true, dictating: false), .start)
  }

  func testReleaseDuringStartupStopsOnceEvenWhenKeyRepeats() {
    var key = ShortcutPress()
    XCTAssertNil(key.release())
    XCTAssertEqual(key.press(hold: true, idle: true, dictating: false), .start)
    XCTAssertNil(key.press(hold: true, idle: true, dictating: false))
    XCTAssertEqual(key.release(), .stop)
    XCTAssertNil(key.release())
  }

  func testLostHoldStopsWithoutRearmingOnModifierRepeat() {
    var key = ShortcutPress()
    XCTAssertEqual(key.press(hold: true, idle: true, dictating: false), .start)
    XCTAssertEqual(key.loseHold(), .stop)
    XCTAssertNil(key.loseHold())
    XCTAssertNil(key.press(hold: true, idle: true, dictating: false))
    XCTAssertNil(key.release())
    XCTAssertEqual(key.press(hold: true, idle: true, dictating: false), .start)
  }

  func testLateReleaseAfterInterruptionCannotStopAnotherTake() {
    var key = ShortcutPress()
    XCTAssertEqual(key.press(hold: true, idle: true, dictating: false), .start)
    key.ended()
    XCTAssertNil(key.press(hold: true, idle: true, dictating: false))
    XCTAssertNil(key.release())
    XCTAssertNil(key.press(hold: true, idle: false, dictating: true))
    XCTAssertNil(key.release())
  }

  func testNeitherBindingControlsAnExistingMeeting() {
    for hold in [false, true] {
      var key = ShortcutPress()
      XCTAssertNil(key.press(hold: hold, idle: false, dictating: false))
      XCTAssertNil(key.press(hold: hold, idle: true, dictating: false))
      XCTAssertNil(key.release())
    }
  }

  func testLaunchOptionsAreNotImportedAlongsideFiles() {
    let files = VoxApp.fileArguments([
      "-psn_0_1234", "-AppleInterfaceStyle", "Dark", "-NSFoo", "/ignored",
      "/tmp/one.wav", "file:///tmp/two%20words.wav",
    ])
    XCTAssertEqual(files.map(\.path), ["/tmp/one.wav", "/tmp/two words.wav"])
  }
}
