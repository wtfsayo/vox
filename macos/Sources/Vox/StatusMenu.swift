import AppKit
import Combine

@MainActor
private final class Command: NSMenuItem, NSMenuItemValidation {
  private let currentTitle: () -> String
  private let run: () -> Void
  private let available: () -> Bool

  init(
    _ title: @escaping () -> String, key: String, modifiers: NSEvent.ModifierFlags,
    enabled: @escaping () -> Bool, action: @escaping () -> Void
  ) {
    currentTitle = title
    run = action
    available = enabled
    super.init(title: title(), action: #selector(performCommand), keyEquivalent: key)
    target = self
    keyEquivalentModifierMask = modifiers
  }

  required init(coder: NSCoder) { fatalError("Vox builds menus in code") }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    let label = currentTitle()
    if title != label { title = label }
    return available()
  }

  @objc private func performCommand() {
    guard available(), NSApp.currentEvent?.type != .keyDown || NSApp.currentEvent?.isARepeat != true
    else { return }
    run()
  }
}

@MainActor
extension NSMenu {
  @discardableResult
  fileprivate func command(
    _ title: @autoclosure @escaping () -> String, _ key: String = "",
    _ modifiers: NSEvent.ModifierFlags = .command,
    symbol: String? = nil,
    enabled: @autoclosure @escaping () -> Bool = true, action: @escaping () -> Void
  ) -> NSMenuItem {
    let item = Command(title, key: key, modifiers: modifiers, enabled: enabled, action: action)
    if let symbol {
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
    addItem(item)
    return item
  }

  fileprivate func branch(_ title: String) -> NSMenu {
    let child = NSMenu(title: title)
    addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
    return child
  }

  fileprivate func note(_ title: String) {
    addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
  }
}

@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
  private let model: AppModel
  private let showRecorder: () -> Void
  private let likelyCall: () -> Bool
  private var item: NSStatusItem?
  private var visibility: NSKeyValueObservation?
  private var updates: AnyCancellable?
  private var sourceUpdates: AnyCancellable?
  private weak var recordingHeader: NSMenuItem?

  init(
    model: AppModel, likelyCall: @escaping () -> Bool = MeetingDetection.current,
    showRecorder: @escaping () -> Void
  ) {
    self.model = model
    self.likelyCall = likelyCall
    self.showRecorder = showRecorder
    super.init()
    installMainMenu()
  }

  func setEnabled(_ enabled: Bool) {
    guard enabled != (item != nil) else { return }
    if let item {
      updates = nil
      sourceUpdates = nil
      visibility = nil
      NSStatusBar.system.removeStatusItem(item)
      self.item = nil
      return
    }
    // A wider item can disappear behind the notch just as recording starts.
    let entry = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item = entry
    entry.behavior = [.removalAllowed]
    let menu = NSMenu(title: "Vox")
    menu.delegate = self
    entry.menu = menu
    entry.button?.setAccessibilityLabel("Vox recording menu")
    visibility = entry.observe(\.isVisible, options: [.initial, .new]) { [weak self] entry, _ in
      DispatchQueue.main.async { [weak self, weak entry] in
        guard let self, let entry, self.item === entry,
          !entry.isVisible || entry.button == nil
        else { return }
        self.model.menuBarMode = false
        self.model.presentWindow?()
      }
    }
    let elapsed = model.$audio.map { Int($0.elapsed) }.removeDuplicates()
    let transcribing = model.library.$entries.map { entries in
      entries.contains { $0.state == .processing || $0.state == .queued }
    }.removeDuplicates()
    updates = model.$phase.combineLatest(elapsed, transcribing)
      .sink { [weak self, weak entry, weak model] phase, seconds, working in
        guard let button = entry?.button, let model else { return }
        let kind = model.isMeeting ? "meeting" : "dictation"
        let time = playbackTime(Double(seconds))
        let symbol: String
        let status: String
        switch phase {
        case .idle:
          symbol = working ? "ellipsis.circle" : "waveform"
          status = working ? "Transcribing on this Mac" : "Vox recording menu"
        case .starting:
          symbol = "mic"
          status = "Starting \(kind)…"
        case .recording:
          symbol = "record.circle.fill"
          status = "Recording \(kind) · \(time)"
        case .paused:
          symbol = "pause.circle.fill"
          status = "Meeting paused · \(time)"
        case .stopping:
          symbol = "stop.circle"
          status = "Saving \(kind)…"
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self?.recordingHeader?.title = status
        button.toolTip = status
        button.setAccessibilityValue(status)
      }
  }

  private func addRecordingChoices(to menu: NSMenu) {
    let model = self.model
    let meeting = likelyCall()
    func dictationItem() {
      if !model.canStartDictation, let last = model.lastDictation {
        menu.command("Review last dictation", symbol: "doc.text", enabled: model.phase == .idle) {
          model.reviewDictation(last.id)
        }
      } else {
        menu.command("Start dictation", symbol: "mic", enabled: model.phase == .idle) {
          startRemoteDictation(model)
        }.subtitle = "Microphone only"
      }
    }
    func meetingItem() {
      menu.command("Record meeting…", symbol: "person.2", enabled: model.phase == .idle) {
        model.prepareMeeting()
      }.subtitle = meeting ? "Possible call · Review audio sources" : nil
    }
    if meeting {
      meetingItem()
      dictationItem()
    } else {
      dictationItem()
      meetingItem()
    }
    menu.command("Transcribe files…", symbol: "doc.badge.plus") {
      model.presentWindow?()
      model.chooseFiles()
    }
    menu.addItem(.separator())
  }

  private func observeSources(in menu: NSMenu, below header: NSMenuItem) {
    // Keep the commands themselves in place while AppKit is tracking the menu.
    func note() -> NSMenuItem {
      let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
      item.isEnabled = false
      item.isHidden = true
      return item
    }
    let tracks = InputTrack.allCases.filter { $0.included(in: model.capturedSource) }
    let rows = tracks.enumerated().map { index, track in
      let failure = note()
      failure.image = NSImage(
        systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
      menu.insertItem(failure, at: menu.index(of: header) + 1 + index)
      let status = note()
      menu.addItem(status)
      return (track: track, failure: failure, status: status)
    }
    let warnings = [note(), note()]
    for warning in warnings { menu.addItem(warning) }

    sourceUpdates = model.$audio.combineLatest(model.$phase)
      .removeDuplicates { previous, next in
        let (a, phase) = previous
        let (b, newPhase) = next
        return phase == newPhase && a.micStatus == b.micStatus && a.systemStatus == b.systemStatus
          && a.micLostAt == b.micLostAt && a.systemLostAt == b.systemLostAt
          && a.warnings == b.warnings
      }
      .sink { audio, phase in
        for row in rows {
          let signal = RecorderSignal(track: row.track, audio: audio, phase: phase)
          if let failure = signal.failure, phase != .idle {
            row.failure.title = failure
            row.failure.subtitle = signal.loss == nil ? nil : signal.detail
            row.failure.isHidden = false
            row.status.isHidden = true
          } else {
            row.failure.isHidden = true
            row.status.isHidden = phase != .recording || signal.detail.isEmpty
            if !row.status.isHidden { row.status.title = "\(row.track.label): \(signal.detail)" }
          }
        }
        // The journal also writes each loss into the warning history. Keep other
        // warnings (including earlier gaps in the same track) below the commands.
        var remaining = warnings.count
        if phase == .recording {
          for warning in audio.warnings.reversed() {
            if rows.contains(where: { row in
              let loss = row.track == .mic ? audio.micLostAt : audio.systemLostAt
              guard let loss else { return false }
              return warning.hasPrefix("\(row.track.label) missing from \(loss).")
            }) {
              continue
            }
            remaining -= 1
            warnings[remaining].title = warning
            if remaining == 0 { break }
          }
        }
        for (index, item) in warnings.enumerated() { item.isHidden = index < remaining }
      }
  }

  func menuDidClose(_ menu: NSMenu) {
    recordingHeader = nil
    sourceUpdates = nil
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    recordingHeader = nil
    sourceUpdates = nil
    menu.removeAllItems()
    let model = self.model
    let last = model.lastDictation
    switch model.phase {
    case .idle:
      addRecordingChoices(to: menu)
      let firstStatus = menu.numberOfItems
      if last?.state == .processing || last?.state == .queued {
        menu.note("Transcribing on this device")
        if let id = last?.id {
          menu.command("Cancel transcription") { model.library.cancel(id) }
        }
      } else if let busy = model.busy {
        menu.note(busy)
      } else if let job = model.library.entries.first(where: { $0.state == .processing }) {
        menu.note("Transcribing on this device")
        menu.command("Show progress") { model.openLibrary(job.id) }
        menu.command("Cancel transcription") { model.library.cancel(job.id) }
      } else if let last, last.state == .failed || last.state == .cancelled {
        menu.note(last.state.displayName)
        if let audio = last.audio, Library.readable(audio) {
          menu.command(
            "Retry dictation",
            enabled: model.canRetryTranscription && model.plan?.cached == true
              && model.lastDictation?.id == last.id && model.lastDictation?.state == last.state
          ) {
            guard let plan = model.plan, plan.cached, Library.readable(audio) else { return }
            model.library.retry(last.id, plan: plan)
            model.showLast()
          }
        }
      } else if model.canCopyLast {
        menu.note("Text ready")
      }
      if model.canCancelWork {
        menu.command("Cancel current task", enabled: model.canCancelWork) { model.cancelWork() }
      }
      if let last {
        if model.canCopyLast {
          menu.command("Copy last dictation", symbol: "doc.on.doc") { model.copyLast() }
        }
        if model.canStartDictation {
          menu.command("Review last dictation", symbol: "doc.text", enabled: model.canReviewLast) {
            model.reviewDictation(last.id)
          }
        }
      }
      if !model.pendingFiles.isEmpty {
        menu.command("Review file batch…", action: model.reviewFiles)
      }
      if menu.numberOfItems > firstStatus { menu.addItem(.separator()) }
      addChoices(to: menu)
    case .starting, .recording, .paused, .stopping:
      let id = model.captureID
      let kind = model.isMeeting ? "meeting" : "dictation"
      let header = NSMenuItem.sectionHeader(
        title: item?.button?.toolTip ?? model.phase.descriptionForRecorder)
      menu.addItem(header)
      recordingHeader = header
      if model.phase == .starting {
        menu.command(
          "Cancel recording", symbol: "xmark.circle",
          enabled: model.captureID == id && model.phase == .starting
        ) { model.stop() }
      } else if model.phase != .stopping {
        let paused = model.phase == .paused
        menu.command(
          model.isMeeting ? "Stop and save" : "Stop and transcribe", symbol: "stop.fill",
          enabled: model.captureID == id && model.phase != .stopping
        ) { model.stop() }
        if model.isMeeting {
          menu.command(
            paused ? "Resume recording" : "Pause recording",
            symbol: paused ? "play.fill" : "pause.fill",
            enabled: model.captureID == id && model.phase == (paused ? .paused : .recording)
          ) {
            model.togglePause()
          }
        }
        menu.command(
          "Discard \(kind)…", symbol: "trash",
          enabled: model.captureID == id && model.phase != .stopping
        ) { model.discardRecording() }
        menu.addItem(.separator())
        menu.command(
          "Show floating recorder", symbol: "waveform",
          enabled: model.captureID == id, action: showRecorder)
        menu.command("Open recorder", symbol: "macwindow") { model.showRecorder() }
      }
      observeSources(in: menu, below: header)
    }
    menu.addItem(.separator())
    if model.phase == .idle {
      menu.command("Open Vox", symbol: "macwindow") { model.presentWindow?() }
    }
    menu.command("Library", symbol: "books.vertical") { model.show(.library) }
    if !model.recoveries.isEmpty {
      menu.command("Interrupted recordings…", symbol: "waveform.badge.exclamationmark") {
        model.showAttention()
      }
    }
    menu.command("Settings…", symbol: "gearshape") { model.presentSettings?() }
    menu.command(model.phase == .idle && !model.hasTemporaryWork ? "Quit Vox" : "Quit Vox…") {
      NSApp.terminate(nil)
    }
  }

  private func addChoices(to menu: NSMenu) {
    let model = self.model
    let language = model.languages.first { $0.code == model.language }?.name ?? model.language
    let languages = menu.branch("Language: \(language)")
    for option in model.recentLanguages {
      languages.command(option.name) { model.language = option.code }.state =
        option.code == model.language ? .on : .off
    }
    let others = model.languages.filter { !model.recentLanguages.contains($0) }
    if !others.isEmpty {
      languages.addItem(.separator())
      for option in others {
        languages.command(option.name) { model.language = option.code }
      }
    }
    let name = model.microphones.first { $0.id == model.microphoneID }?.name
    let current = model.microphoneID.isEmpty ? "System default" : name ?? "Unavailable"
    let microphones = menu.branch("Microphone: \(current)")
    microphones.command("System default") { model.microphoneID = "" }.state =
      model.microphoneID.isEmpty ? .on : .off
    for device in model.microphones {
      microphones.command(device.name) { model.microphoneID = device.id }.state =
        device.id == model.microphoneID ? .on : .off
    }
    microphones.command("Refresh devices") { model.refreshDevices() }
    let modes = menu.branch("Mode: \(model.mode.rawValue.capitalized)")
    for mode in VoxMode.allCases {
      modes.command(mode.rawValue.capitalized) { model.mode = mode }.state =
        mode == model.mode ? .on : .off
    }
  }

  private func installMainMenu() {
    let model = self.model
    let root = NSMenu()
    let app = root.branch("Vox")
    app.addItem(
      withTitle: "About Vox", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: "")
    app.addItem(.separator())
    app.command("Settings…", ",") { model.presentSettings?() }
    app.addItem(.separator())
    app.command("Hide Vox", "h", enabled: model.phase == .idle) { NSApp.hide(nil) }
    app.command("Quit Vox", "q") { NSApp.terminate(nil) }

    let file = root.branch("File")
    file.command("New recording", "n", enabled: model.phase == .idle) { model.newRecording() }
    file.command("Transcribe files…", "o") {
      model.presentWindow?()
      model.chooseFiles()
    }
    file.command("Cancel current task", enabled: model.canCancelWork) { model.cancelWork() }
    file.addItem(.separator())
    file.addItem(
      withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

    let edit = root.branch("Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(
      withTitle: "Select all", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

    edit.addItem(.separator())
    edit.command("Search Library", "f", enabled: NSApp.keyWindow is WorkspaceWindow) {
      (NSApp.keyWindow as? WorkspaceWindow)?.findInLibrary()
    }

    let recording = root.branch("Recording")
    recording.command(
      model.canStartDictation ? "Start dictation" : "Review last dictation",
      "d", [.command, .shift], enabled: model.phase == .idle
    ) { model.startDictation() }
    recording.command(
      "Record meeting…", "r", [.command, .shift], enabled: model.phase == .idle
    ) { model.prepareMeeting() }
    recording.command(
      model.phase == .starting ? "Cancel recording" : "Stop recording", ".",
      enabled: model.phase != .idle && model.phase != .stopping
    ) { model.stop() }
    recording.command(
      model.phase == .paused ? "Resume meeting" : "Pause meeting", "p", [.command, .shift],
      enabled: model.isMeeting && (model.phase == .recording || model.phase == .paused)
    ) { model.togglePause() }
    recording.command(
      "Discard dictation…", ".", [.command, .shift],
      enabled: !model.isMeeting && model.phase == .recording
    ) { model.discardRecording() }
    recording.addItem(.separator())
    recording.command("Open last dictation", "l", enabled: model.canReviewLast) {
      model.showLast()
    }
    recording.command("Copy last dictation", enabled: model.canCopyLast) { model.copyLast() }

    let windows = root.branch("Window")
    windows.addItem(
      withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windows.command(
      model.selectedID != nil || model.reviewingBatch ? "Back to Library" : "Back to Recorder",
      "[", enabled: model.page == .library && NSApp.keyWindow is WorkspaceWindow
    ) {
      (NSApp.keyWindow as? WorkspaceWindow)?.navigate()
    }
    windows.command("Recorder", "1") { model.showRecorder() }
    windows.command("Library", "2") { model.show(.library) }
    windows.command(
      "Show floating recorder", "3", enabled: model.phase != .idle, action: showRecorder)
    NSApp.mainMenu = root
    NSApp.windowsMenu = windows
  }
}
