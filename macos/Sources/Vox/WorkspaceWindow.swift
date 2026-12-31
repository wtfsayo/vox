import AppKit
import Combine
import SwiftUI

@MainActor
final class WorkspaceWindow: NSWindow {
  private static let minimum = NSSize(width: 390, height: 452)
  private let model: AppModel
  private var titleUpdates: AnyCancellable?

  init(model: AppModel) {
    self.model = model
    let size = NSSize(width: 468, height: 626)
    super.init(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    isRestorable = false
    tabbingMode = .disallowed
    toolbarStyle = .unified
    toolbar = NSToolbar(identifier: "Vox")
    let host = NSHostingController(
      rootView: RootView(model: model) { [weak self] in
        self?.navigate()
      }.frame(minWidth: Self.minimum.width, minHeight: 400))
    host.sizingOptions = [.minSize]
    contentViewController = host
    contentMinSize = Self.minimum
    setContentSize(size)

    titleUpdates = model.$page.combineLatest(model.$phase).sink { [weak self] page, phase in
      guard let self else { return }
      let active = page != .library && phase != .idle
      self.title =
        page == .library
        ? "Library" : active ? (self.model.isMeeting ? "Meeting" : "Dictation") : "Vox"
      self.titleVisibility = active ? .visible : .hidden
    }
  }

  func restoreFrame() {
    center()
    setFrameAutosaveName("Vox main window")
    let minimum = Self.minimum
    let size = contentView?.bounds.size ?? frame.size
    if size.width < minimum.width || size.height < minimum.height {
      setContentSize(
        NSSize(width: max(minimum.width, size.width), height: max(minimum.height, size.height)))
      setFrame(constrainFrameRect(frame, to: screen), display: false)
    }
  }

  @objc func navigate() {
    if model.page != .library {
      model.show(.library)
    } else if model.selectedID != nil || model.reviewingBatch {
      model.browseLibrary()
      model.sidebarHidden = false
    } else {
      model.showRecorder()
    }
  }

  @objc func findInLibrary() {
    model.showLibraryOverview()
    DispatchQueue.main.async { [weak self] in self?.model.focusLibrarySearch.send() }
  }
}
