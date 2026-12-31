import AppKit
import SwiftUI

@Observable
final class RecorderPointer {
  var pressed = false
  var location: CGPoint?
}

@MainActor
final class RecorderPanel: NSPanel {
  private let model: AppModel
  private let pointer = RecorderPointer()
  private var press: (event: NSEvent, phase: CapturePhase, result: JobState?, dragging: Bool)?
  private let defaults: UserDefaults
  private static let positionKey = "recorderPosition"

  init(model: AppModel, defaults: UserDefaults = .standard) {
    self.model = model
    self.defaults = defaults
    super.init(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    title = "Vox recorder"
    isReleasedWhenClosed = false
    isRestorable = false
    level = .floating
    isFloatingPanel = true
    hidesOnDeactivate = false
    canHide = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    backgroundColor = .clear
    isOpaque = false
    hasShadow = true
    let strip = NSHostingView(rootView: RecorderView(model: model, pointer: pointer))
    strip.sizingOptions = []
    contentView = strip
  }

  // Decide before SwiftUI starts tracking a button. Even dragging from Stop is safe.
  override func sendEvent(_ event: NSEvent) {
    switch (event.type, press) {
    case (.leftMouseDown, _) where !event.modifierFlags.contains(.control):
      press = (event, model.phase, model.lastDictation?.state, false)
      pointer.pressed = true
      pointer.location = CGPoint(
        x: event.locationInWindow.x, y: frame.height - event.locationInWindow.y)
    case (.leftMouseDragged, let start?):
      let offset = start.event.locationInWindow
      let point = event.locationInWindow
      let dx = point.x - offset.x
      let dy = point.y - offset.y
      guard start.dragging || hypot(dx, dy) >= 6 else { return }
      press?.dragging = true
      pointer.location = nil
      setFrameOrigin(NSPoint(x: frame.minX + dx, y: frame.minY + dy))
    case (.leftMouseUp, let start?):
      press = nil
      pointer.pressed = false
      pointer.location = nil
      if start.dragging {
        finishDrag()
      } else if isVisible, start.phase == model.phase,
        model.phase != .idle || start.result == model.lastDictation?.state
      {
        // AppKit controls can consume mouse-up inside their mouse-down tracking loop.
        NSApp.postEvent(event, atStart: true)
        super.sendEvent(start.event)
      }
    default:
      super.sendEvent(event)
    }
  }

  override func orderOut(_ sender: Any?) {
    press = nil
    pointer.pressed = false
    pointer.location = nil
    super.orderOut(sender)
  }

  func present(size: NSSize) -> Bool {
    let visible = isVisible && isOnActiveSpace
    let target =
      visible ? screen : NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
    guard let bounds = (target ?? NSScreen.main)?.visibleFrame,
      bounds.width >= size.width, bounds.height >= size.height + 24
    else {
      orderOut(nil)
      return false
    }
    var anchor = NSPoint(x: bounds.midX, y: bounds.minY + 24)
    if visible {
      anchor = NSPoint(x: frame.midX, y: frame.minY)
    } else if let saved = defaults.string(forKey: Self.positionKey) {
      let fraction = NSPointFromString(saved)
      anchor = NSPoint(
        x: bounds.minX + fraction.x * bounds.width, y: bounds.minY + fraction.y * bounds.height)
    }
    let origin = NSPoint(x: anchor.x - size.width / 2, y: anchor.y)
    setFrame(Self.clamped(NSRect(origin: origin, size: size), to: bounds), display: true)
    orderFrontRegardless()
    guard isVisible, isOnActiveSpace, screen != nil else {
      orderOut(nil)
      return false
    }
    return true
  }

  private func finishDrag() {
    guard let bounds = (screen ?? NSScreen.main)?.visibleFrame else { return }
    let placed = Self.clamped(frame, to: bounds)
    setFrameOrigin(placed.origin)
    let fraction = NSPoint(
      x: (placed.midX - bounds.minX) / bounds.width,
      y: (placed.minY - bounds.minY) / bounds.height)
    defaults.set(NSStringFromPoint(fraction), forKey: Self.positionKey)
  }

  private static func clamped(_ rect: NSRect, to bounds: NSRect) -> NSRect {
    var result = rect
    result.origin.x = min(max(bounds.minX, rect.minX), bounds.maxX - rect.width)
    result.origin.y = min(max(bounds.minY, rect.minY), bounds.maxY - rect.height)
    return result
  }
}
