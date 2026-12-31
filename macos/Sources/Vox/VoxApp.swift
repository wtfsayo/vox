import AppKit
import Carbon
import Combine
import SwiftUI

enum LocalClipboard {
  @MainActor static func write(_ text: String, to clipboard: NSPasteboard = .general) -> Bool {
    clipboard.prepareForNewContents(with: .currentHostOnly)
    return clipboard.setString(text, forType: .string)
  }
}

@MainActor
func startRemoteDictation(_ model: AppModel) {
  guard model.phase == .idle else { return }
  guard model.busy == nil, model.plan?.cached == true else {
    model.show(.dictation)
    return
  }
  model.startDictation()
}

@main
@MainActor
final class VoxApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static func main() {
    let app = NSApplication.shared
    let workspace: Workspace
    do {
      workspace = try Workspace(root: Workspace.defaultRoot)
    } catch {
      app.setActivationPolicy(.regular)
      app.activate()
      NSAlert(error: error).runModal()
      return
    }
    let delegate = VoxApp()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime((delegate, workspace)) { app.run() }
  }

  private let model = AppModel()
  private lazy var menus = StatusMenu(model: model) { [weak self] in _ = self?.presentRecorder() }
  private lazy var window = WorkspaceWindow(model: model)
  private var settings: NSWindow?
  private lazy var recorder = RecorderPanel(model: model)
  private var subscriptions = Set<AnyCancellable>()
  private var pendingFiles: [URL] = []
  private var launched = false
  private var quittingAfterSave = false
  private var confirming = false
  private var suspended = Set<String>()

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    window.delegate = self
    window.restoreFrame()

    model.presentWindow = { [weak self] in self?.presentWindow() }
    model.presentSettings = { [weak self] in self?.presentSettings() }
    model.presentRecorder = { [weak self] in self?.presentRecorder() ?? false }
    model.hideRecorder = { [weak self] in
      self?.recorder.orderOut(nil)
      self?.updateDock()
    }
    model.onStopped = { [weak self] saved in self?.stopped(saved: saved) }
    model.$menuBarMode.removeDuplicates().sink { [weak self] enabled in
      guard let self else { return }
      self.menus.setEnabled(enabled)
      if !enabled && self.launched && !self.window.isVisible && self.settings?.isKeyWindow != true {
        self.presentWindow()
      }
    }.store(in: &subscriptions)
    model.$phase.removeDuplicates().dropFirst().sink { [weak self] phase in
      if phase == .idle || phase == .stopping { Shortcuts.shared.ended() }
      guard let self else { return }
      let message: String
      switch phase {
      case .starting: message = "Starting recorder"
      case .recording: message = self.model.isMeeting ? "Recording meeting" : "Recording dictation"
      case .paused: message = "Recording paused"
      case .stopping: message = "Stopping recorder"
      case .idle: message = "Recorder off"
      }
      NSAccessibility.post(
        element: NSApplication.shared, notification: .announcementRequested,
        userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }.store(in: &subscriptions)
    var previousLoss: String?
    var previousWarning: String?
    model.$audio.combineLatest(model.$phase).sink { [weak model] audio, phase in
      guard let model else { return }
      let loss = audio.sourceWarning(for: model.capturedSource, phase: phase)?.announcement
      let warning = audio.warnings.last
      defer {
        previousLoss = loss
        previousWarning = warning
      }
      guard phase == .recording,
        let message = loss != previousLoss ? loss : (warning != previousWarning ? warning : nil)
      else { return }
      NSAccessibility.post(
        element: NSApplication.shared, notification: .announcementRequested,
        userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }.store(in: &subscriptions)
    observeInterruptions()
    Shortcuts.shared.install(for: model)
    model.load()
    launched = true
    for file in Self.fileArguments(CommandLine.arguments.dropFirst())
    where !pendingFiles.contains(file) {
      pendingFiles.append(file)
    }
    if !pendingFiles.isEmpty {
      openFiles(pendingFiles)
      pendingFiles.removeAll()
    } else if !model.menuBarMode || !model.recoveries.isEmpty || !isLoginLaunch {
      presentWindow()
    } else {
      updateDock()
    }
  }

  nonisolated static func fileArguments(_ arguments: ArraySlice<String>) -> [URL] {
    var files: [URL] = []
    var options = true
    var iterator = arguments.makeIterator()
    while let argument = iterator.next() {
      if options && argument == "--" {
        options = false
        continue
      }
      if options && argument.hasPrefix("-") {
        if argument.hasPrefix("-Apple") || argument.hasPrefix("-NS") {
          _ = iterator.next()
        }
        continue
      }
      let file =
        argument.hasPrefix("file:") ? URL(string: argument) : URL(fileURLWithPath: argument)
      if let file, file.isFileURL, !argument.isEmpty,
        argument.hasPrefix("/") || argument.hasPrefix("file:")
          || FileManager.default.fileExists(atPath: file.path)
      {
        files.append(file)
      }
    }
    return files
  }

  private var isLoginLaunch: Bool {
    let event = NSAppleEventManager.shared().currentAppleEvent
    return event?.eventID == AEEventID(kAEOpenApplication)
      && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        == OSType(keyAELaunchedAsLogInItem)
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    let files = urls.filter(\.isFileURL)
    if launched { openFiles(files) } else { pendingFiles.append(contentsOf: files) }
  }

  private func openFiles(_ files: [URL]) {
    presentWindow()
    model.addFiles(files)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    presentWindow()
    return true
  }

  private func presentWindow() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate()
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }

  private func presentSettings() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate()
    if settings == nil {
      let size = NSSize(width: 650, height: 420)
      let preferences = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
      preferences.title = "Vox Settings"
      preferences.toolbarStyle = .unified
      // AppKit only extends the glass sidebar through the title bar with a toolbar.
      preferences.toolbar = NSToolbar(identifier: "Vox Settings")
      preferences.isReleasedWhenClosed = false
      preferences.delegate = self
      let host = NSHostingController(rootView: SettingsView(model: model))
      host.sizingOptions = []
      preferences.contentViewController = host
      preferences.setContentSize(size)
      preferences.center()
      settings = preferences
    }
    settings?.makeKeyAndOrderFront(nil)
  }

  private func updateDock() {
    let menuOnly =
      model.menuBarMode && !window.isVisible && !window.isMiniaturized && !recorder.isVisible
      && settings?.isVisible != true
    NSApp.setActivationPolicy(menuOnly ? .accessory : .regular)
  }

  private func presentRecorder() -> Bool {
    guard suspended.isEmpty else { return false }
    return recorder.present(size: RecorderView.panelSize(for: model))
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    if recorder.isVisible && !presentRecorder() { model.interrupted() }
  }

  private func observeInterruptions() {
    let workspace = NSWorkspace.shared.notificationCenter
    let distributed = DistributedNotificationCenter.default()
    distributed.addObserver(
      self, selector: #selector(locked(_:)), name: Notification.Name("com.apple.screenIsLocked"),
      object: nil, suspensionBehavior: .deliverImmediately)
    distributed.addObserver(
      self, selector: #selector(unlocked(_:)),
      name: Notification.Name("com.apple.screenIsUnlocked"),
      object: nil, suspensionBehavior: .deliverImmediately)
    let pairs = [
      (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
      (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
      (
        NSWorkspace.sessionDidResignActiveNotification,
        NSWorkspace.sessionDidBecomeActiveNotification
      ),
    ]
    for (stop, resume) in pairs {
      workspace.publisher(for: stop).sink { [weak self] _ in
        self?.interrupt(stop.rawValue)
      }.store(in: &subscriptions)
      workspace.publisher(for: resume).sink { [weak self] _ in
        self?.suspended.remove(stop.rawValue)
      }.store(in: &subscriptions)
    }
  }

  @objc private func locked(_ notification: Notification) { interrupt("lock") }
  @objc private func unlocked(_ notification: Notification) { suspended.remove("lock") }

  private func interrupt(_ reason: String) {
    let first = suspended.isEmpty
    suspended.insert(reason)
    guard first else { return }
    Shortcuts.shared.ended()
    model.interrupted()
  }

  func windowWillClose(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in self?.updateDock() }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard sender === window, model.phase != .idle else { return true }
    guard !confirming, model.phase != .stopping else { return false }
    switch confirmStop(quitting: false) {
    case .alertFirstButtonReturn:
      model.stop()
      return false
    case .alertSecondButtonReturn:
      return model.phase == .idle || presentRecorder()
    default:
      return false
    }
  }

  private func confirmStop(quitting: Bool) -> NSApplication.ModalResponse {
    confirming = true
    defer { confirming = false }
    let alert = NSAlert()
    alert.messageText = model.isMeeting ? "Stop and save this meeting?" : "Stop this dictation?"
    alert.informativeText =
      quitting
      ? "Vox will wait for the recording to stop before quitting."
      : "If you close the window, the recorder will stay on screen."
    alert.addButton(withTitle: model.isMeeting ? "Stop and save" : "Stop and transcribe")
    alert.addButton(withTitle: quitting ? "Keep Vox open" : "Close window and keep recorder")
    if !quitting { alert.addButton(withTitle: "Cancel") }
    alert.buttons.last?.keyEquivalent = "\u{1b}"
    NSApp.activate()
    return alert.runModal()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !confirming, !quittingAfterSave, !model.isRecovering else { return .terminateCancel }
    if model.phase != .idle {
      guard model.phase != .stopping, confirmStop(quitting: true) == .alertFirstButtonReturn,
        model.phase != .idle
      else {
        return .terminateCancel
      }
      quittingAfterSave = true
      model.stop()
      return .terminateCancel
    }
    guard model.scanRecoveries() else {
      presentWindow()
      return .terminateCancel
    }
    let interrupted = model.recoveries
    if model.hasTemporaryWork || model.canCancelWork || !model.pendingFiles.isEmpty
      || model.library.entries.contains(where: {
        $0.state == .queued || $0.state == .processing
      })
    {
      confirming = true
      defer { confirming = false }
      let alert = NSAlert()
      alert.messageText = "Quit Vox?"
      var consequences: [String] = []
      if let warning = model.temporaryWorkWarning { consequences.append(warning) }
      if !model.pendingFiles.isEmpty {
        consequences.append("Files you haven’t submitted leave the batch.")
      }
      if model.canCancelWork { consequences.append("The current setup task stops.") }
      if model.library.entries.contains(where: {
        !$0.temporary && ($0.state == .queued || $0.state == .processing)
      }) {
        consequences.append("Saved recordings and unfinished transcriptions stay in Library.")
      }
      alert.informativeText = consequences.joined(separator: "\n\n")
      alert.addButton(withTitle: "Keep Vox open")
      alert.addButton(withTitle: "Quit Vox").hasDestructiveAction = true
      NSApp.activate()
      guard alert.runModal() == .alertSecondButtonReturn, model.phase == .idle else {
        return .terminateCancel
      }
    }
    guard model.library.flush(), model.library.discardTemporaryAudio(interrupted: interrupted)
    else {
      model.scanRecoveries()
      presentWindow()
      return .terminateCancel
    }
    return .terminateNow
  }

  private func stopped(saved: Bool) {
    guard quittingAfterSave else { return }
    quittingAfterSave = false
    guard saved else {
      presentWindow()
      return
    }
    DispatchQueue.main.async { NSApp.terminate(nil) }
  }

  func applicationWillTerminate(_ notification: Notification) {
    DistributedNotificationCenter.default().removeObserver(self)
    Shortcuts.shared.shutdown()
    model.shutdown()
  }
}
