import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

struct ShortcutPress: Sendable {
  enum Action: Sendable { case start, stop }
  private(set) var down = false
  private var ownsHold = false

  mutating func press(hold: Bool, idle: Bool, dictating: Bool) -> Action? {
    guard !down else { return nil }
    down = true
    ownsHold = hold && idle
    if idle { return .start }
    return !hold && dictating ? .stop : nil
  }

  mutating func release() -> Action? {
    down = false
    return loseHold()
  }

  // Keep suppressing repeats when a modifier goes up before Space.
  mutating func loseHold() -> Action? {
    defer { ownsHold = false }
    return ownsHold ? .stop : nil
  }

  // The take can end via the strip while the physical key is still down.
  mutating func ended() { ownsHold = false }
}

private enum BindingChoice: String, CaseIterable {
  case off = "Off"
  case option = "Option–Command–Space"
  case alternate = "Option–Shift–Space"
  case shift = "Control–Shift–Space"

  var held: Bool {
    let flags = NSEvent.modifierFlags
    switch self {
    case .off: return false
    case .option: return flags.contains([.option, .command])
    case .alternate: return flags.contains([.option, .shift])
    case .shift: return flags.contains([.control, .shift])
    }
  }

  var modifiers: UInt32 {
    switch self {
    case .off: return 0
    case .option: return UInt32(optionKey | cmdKey)
    case .alternate: return UInt32(optionKey | shiftKey)
    case .shift: return UInt32(controlKey | shiftKey)
    }
  }
}

@MainActor
final class Shortcuts: ObservableObject {
  static let shared = Shortcuts()
  @Published fileprivate var hold = UserDefaults.standard.bool(forKey: "holdToDictate") {
    didSet {
      UserDefaults.standard.set(hold, forKey: "holdToDictate")
      if oldValue != hold { finishHold() }
    }
  }
  @Published fileprivate private(set) var choice = BindingChoice.off
  @Published fileprivate private(set) var conflict: String?
  private weak var model: AppModel?
  private var handler: EventHandlerRef?
  private var registration: EventHotKeyRef?
  private var generation: UInt32 = 0
  private var press = ShortcutPress()
  private var watchdog: Timer?
  private var pressedAt = 0.0
  private let signature: OSType = 0x566F_7821

  func install(for model: AppModel) {
    self.model = model
    var kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map {
      EventTypeSpec(eventClass: UInt32(kEventClassKeyboard), eventKind: UInt32($0))
    }
    let result = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, _ in
        guard let event else { return OSStatus(eventNotHandledErr) }
        var token = EventHotKeyID()
        let result = GetEventParameter(
          event, EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &token)
        guard result == noErr else { return result }
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        return MainActor.assumeIsolated { Shortcuts.shared.receive(token, pressed: pressed) }
      }, 2, &kinds, nil, &handler)
    guard result == noErr else {
      conflict = "Shortcuts are unavailable. Use the Recording menu in Vox."
      return
    }
    if let value = UserDefaults.standard.string(forKey: "dictationShortcut"),
      let saved = BindingChoice(rawValue: value)
    {
      select(saved)
    }
  }

  fileprivate func select(_ next: BindingChoice) {
    guard handler != nil else { return }
    conflict = nil
    if next != choice {
      let id = EventHotKeyID(signature: signature, id: generation &+ 1)
      var replacement: EventHotKeyRef?
      if next != .off {
        let result = RegisterEventHotKey(
          UInt32(kVK_Space), next.modifiers, id,
          GetApplicationEventTarget(), 0, &replacement)
        guard result == noErr, replacement != nil else {
          let active =
            choice == .off ? "No shortcut is active." : "\(choice.rawValue) is still active."
          conflict = "\(next.rawValue) is unavailable. \(active)"
          return
        }
      }
      unregister()
      generation = id.id
      registration = replacement
      choice = next
    }
    UserDefaults.standard.set(next.rawValue, forKey: "dictationShortcut")
  }

  private func receive(_ token: EventHotKeyID, pressed: Bool) -> OSStatus {
    guard token.signature == signature, token.id == generation, registration != nil,
      let model
    else { return OSStatus(eventNotHandledErr) }
    if !pressed {
      release()
    } else if !press.down {
      let available = NSApp.modalWindow == nil && NSApp.keyWindow?.attachedSheet == nil
      let action = press.press(
        hold: hold, idle: available && model.phase == .idle,
        dictating: !model.isMeeting && model.phase != .idle)
      pressedAt = ProcessInfo.processInfo.systemUptime
      let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.checkRelease() }
      }
      watchdog = timer
      RunLoop.main.add(timer, forMode: .common)
      switch action {
      case .start:
        startRemoteDictation(model)
        if model.phase == .idle { press.ended() }
      case .stop: model.stop()
      case nil: break
      }
    }
    return noErr
  }

  private func checkRelease() {
    // Check only the registered key, not a stream of other applications' input.
    if !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Space)) {
      release()
    } else if hold && (!choice.held || ProcessInfo.processInfo.systemUptime - pressedAt >= 120) {
      finishHold()
    }
  }

  private func finishHold() {
    if press.loseHold() == .stop, model?.isMeeting == false { model?.stop() }
  }

  private func release() {
    watchdog?.invalidate()
    watchdog = nil
    if press.release() == .stop, model?.isMeeting == false { model?.stop() }
  }

  func ended() { press.ended() }

  private func unregister() {
    if let registration { UnregisterEventHotKey(registration) }
    registration = nil
    release()
  }

  func shutdown() {
    unregister()
    if let handler { RemoveEventHandler(handler) }
    handler = nil
  }
}

struct SystemPreferencesView: View {
  @ObservedObject private var shortcuts = Shortcuts.shared
  @State private var login = SMAppService.mainApp.status
  @State private var changingLogin = false
  @State private var loginError: String?

  @ObservedObject var model: AppModel

  init(model: AppModel) {
    self.model = model
  }

  var body: some View {
    Section {
      Toggle("Keep Vox in the menu bar", isOn: $model.menuBarMode)
        .help("Close the main window to use Vox from the menu bar. Reopen Vox to show the window.")
      Toggle(
        "Open Vox at login",
        isOn: Binding(
          get: { login == .enabled || login == .requiresApproval }, set: changeLogin)
      )
      .disabled(changingLogin)
      .onAppear { login = SMAppService.mainApp.status }
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      ) { _ in
        login = SMAppService.mainApp.status
      }
      if login == .requiresApproval {
        Button("Approve Vox in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
      }
      if let loginError { Text(loginError).foregroundStyle(.red) }
    }

    Section("Dictation") {
      Picker(
        "Global shortcut", selection: Binding(get: { shortcuts.choice }, set: shortcuts.select)
      ) {
        ForEach(BindingChoice.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
      }
      if let conflict = shortcuts.conflict {
        HStack {
          Text(conflict).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
          Spacer()
          if shortcuts.choice != .off {
            Button("Turn off shortcut") { shortcuts.select(.off) }.fixedSize()
          }
        }
      }
      if shortcuts.choice != .off {
        Picker("Behavior", selection: $shortcuts.hold) {
          Text("Press to start and stop").tag(false)
          Text("Hold to dictate").tag(true)
        }
        if shortcuts.hold {
          Text("Release to stop. Vox stops automatically after two minutes.")
            .font(.callout).foregroundStyle(.secondary)
        }
      }
    }

    Section("Privacy & Security") {
      PrivacyButton(title: "Microphone", pane: "Privacy_Microphone")
      PrivacyButton(title: "System Audio Recording", pane: "Privacy_ScreenCapture")
    }
  }

  private func changeLogin(_ enabled: Bool) {
    changingLogin = true
    loginError = nil
    Task { @MainActor in
      do {
        if enabled {
          try SMAppService.mainApp.register()
        } else {
          try await SMAppService.mainApp.unregister()
        }
      } catch { loginError = error.localizedDescription }
      login = SMAppService.mainApp.status
      changingLogin = false
    }
  }
}
