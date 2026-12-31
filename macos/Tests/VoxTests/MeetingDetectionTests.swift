import XCTest

@testable import Vox

final class MeetingDetectionTests: XCTestCase {
  func testNoCallForPlaybackRecordingOrUnrelatedApps() {
    var activity = MeetingDetection()
    XCTAssertFalse(activity.likelyCall)
    activity.observe(bundleID: "us.zoom.xos", input: false, output: false)
    activity.observe(bundleID: "com.google.Chrome.helper", input: false, output: true)
    activity.observe(bundleID: "com.microsoft.teams2", input: true, output: false)
    activity.observe(bundleID: "org.wtfsayo.Vox", input: true, output: true)
    activity.observe(bundleID: "com.google.Chromebook", input: true, output: true)
    XCTAssertFalse(activity.likelyCall)
  }

  func testActiveCallIncludesSeparateBrowserHelpersInEitherOrder() {
    for inputFirst in [true, false] {
      var activity = MeetingDetection()
      activity.observe(bundleID: "com.google.Chrome.helper", input: inputFirst, output: !inputFirst)
      XCTAssertFalse(activity.likelyCall)
      activity.observe(bundleID: "com.google.Chrome", input: !inputFirst, output: inputFirst)
      XCTAssertTrue(activity.likelyCall)
    }
  }

  func testActiveNativeMeeting() {
    var activity = MeetingDetection()
    activity.observe(bundleID: "us.zoom.xos", input: true, output: true)
    XCTAssertTrue(activity.likelyCall)
  }
}
