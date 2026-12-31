import AVFoundation
import SwiftUI

struct Studio: View {
  @ObservedObject var model: AppModel
  var split: Bool = false
  @State private var choosingLanguage = false
  @State private var showingOutput = false
  @State private var permission = AVCaptureDevice.authorizationStatus(for: .audio)

  private var meeting: Bool { model.page == .meeting }
  private var needsMic: Bool { !meeting || model.source != .system }
  private var missingInput: Bool {
    needsMic && (permission == .denied || permission == .restricted || model.dictationInput == nil)
  }
  private var needsSetup: Bool {
    model.plan?.cached != true || (model.languages.isEmpty && model.catalogProblem != nil)
  }
  private var language: String {
    model.languages.first { $0.code == model.language }?.name ?? model.language
  }

  var body: some View {
    GeometryReader { area in
      let compact = area.size.height < 500
      VStack(spacing: 0) {
        ModeSwitch(meeting: modeSelection)
          .padding(.top, compact ? 8 : split ? 35 : 23)
        GeometryReader { viewport in
          ScrollView {
            Group {
              if meeting {
                meetingSetup(compact: compact)
              } else if missingInput || needsSetup {
                setup.padding(.vertical, 24)
              } else {
                dictation(diameter: compact ? 128 : split ? 194 : 186, wide: split)
              }
            }
            .frame(maxWidth: 404)
            .padding(.horizontal, compact ? 20 : 28)
            .frame(maxWidth: .infinity, minHeight: viewport.size.height)
          }
          .scrollBounceBehavior(.basedOnSize)
        }
        if meeting {
          meetingFooter(compact: compact)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, compact ? 20 : 28)
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      guard status != permission else { return }
      permission = status
      if model.phase == .idle { model.refreshDevices() }
    }
  }

  private var modeSelection: Binding<Bool> {
    Binding(
      get: { meeting },
      set: { isMeeting in
        if isMeeting {
          guard !meeting else { return }
          model.prepareMeeting()
        } else {
          guard meeting else { return }
          if model.phase == .idle { model.newRecording() } else { model.show(.dictation) }
        }
      })
  }

  private func dictation(diameter: CGFloat, wide: Bool) -> some View {
    let compact = diameter < 150
    return VStack(spacing: 0) {
      Spacer(minLength: 12)
      Button(action: model.recordFromWorkspace) {
        DictationDial()
          .frame(width: diameter, height: diameter).contentShape(Circle())
      }
      .buttonStyle(DialButtonStyle())
      .accessibilityLabel("Start dictation")
      .help("Start dictation (⇧⌘D)")
      .disabled(model.busy != nil)
      Text("Start dictation").font(.system(size: compact ? 23 : 28, weight: .medium))
        .padding(.top, compact ? 6 : wide ? 19 : 16).accessibilityHidden(true)
      HStack(spacing: 5) {
        Image(systemName: "shift").keyCap()
        Image(systemName: "command").keyCap()
        Text("D").keyCap()
      }
      .accessibilityElement(children: .ignore).accessibilityLabel("Shift Command D")
      .foregroundStyle(.secondary)
      .padding(.top, compact ? 8 : 15)
      Spacer(minLength: 12)
      HStack(spacing: 10) {
        microphoneMenu.frame(width: 173, alignment: .leading)
        Divider().frame(height: 20)
        languageButton(fontSize: 15).frame(maxWidth: 100, alignment: .leading)
      }
      .padding(.horizontal, 16).frame(width: 326, height: 50)
      .voxGlass(radius: 25, interactive: true)
      retention.padding(.top, compact ? 6 : wide ? 18 : 17)
    }
    .padding(.top, compact ? 0 : wide ? 28 : 6)
    .padding(.bottom, compact ? 10 : wide ? 35 : 33)
    .voxGlassContainer(spacing: 14)
  }

  private var microphoneMenu: some View {
    let device = model.dictationInput?.name ?? "Microphone unavailable"
    let display = compactDeviceName(device)
    return Menu {
      MicrophoneMenu(model: model)
    } label: {
      HStack(spacing: 10) {
        if !meeting { Image(systemName: "mic").accessibilityHidden(true) }
        Text(display).lineLimit(1).truncationMode(.tail)
        chevron
      }
      .font(.system(size: 15, weight: meeting ? .regular : .medium))
      .foregroundStyle(meeting ? Color.secondary : .primary)
      .frame(minHeight: meeting ? nil : 44, alignment: .leading)
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    .font(.system(size: 15, weight: meeting ? .regular : .medium))
    .fixedSize(horizontal: false, vertical: true)
    .help(device).accessibilityLabel("Microphone").accessibilityValue(device)
    .disabled(model.microphones.isEmpty && model.microphoneID.isEmpty)
  }

  private func compactDeviceName(_ name: String) -> String {
    let suffix = "microphone"
    guard name.lowercased().hasSuffix(suffix) else { return name }
    return String(name.dropLast(suffix.count)) + "Mic"
  }

  private var chevron: some View {
    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(
      .secondary
    )
    .accessibilityHidden(true)
  }

  private func languageButton(fontSize: CGFloat = 15) -> some View {
    Button {
      choosingLanguage = true
    } label: {
      HStack(spacing: 8) {
        Label(language, systemImage: "globe").lineLimit(1).truncationMode(.tail)
        chevron
      }.frame(minHeight: 44).contentShape(Rectangle())
    }
    .buttonStyle(.plain).font(.system(size: fontSize, weight: .medium))
    .help("Spoken language: \(language)")
    .accessibilityLabel("Spoken language").accessibilityValue(language)
    .disabled(model.languages.isEmpty || model.busy != nil)
    .popover(isPresented: $choosingLanguage) { LanguageSearch(model: model) }
  }

  private var setup: some View {
    VStack(spacing: 22) {
      Image(systemName: missingInput ? "mic.slash" : "waveform")
        .font(.system(size: 44)).foregroundStyle(.secondary).accessibilityHidden(true)
      Text(missingInput ? "Set up your microphone" : "Set up dictation").voxTitle()
      if missingInput { microphoneRecovery }
      if needsSetup { TranscriptionSetup(model: model) }
    }
    .frame(maxWidth: 364)
  }

  private var microphoneRecovery: some View {
    VStack(alignment: .leading, spacing: 8) {
      if permission == .denied {
        Text("Turn on microphone access for Vox in System Settings.")
        PrivacyButton(title: "Open Microphone Settings…", pane: "Privacy_Microphone")
      } else if permission == .restricted {
        Text(
          meeting
            ? "Microphone access is restricted. Turn on This Mac and turn off Microphone to record app audio only."
            : "Microphone access is restricted on this Mac. You can still transcribe files.")
      } else if model.microphones.isEmpty && model.microphoneID.isEmpty {
        DeviceProblem(model: model, message: "Connect a microphone, then check devices again.")
      } else {
        Text("Choose another microphone or reconnect the selected one.")
        MicrophonePicker(model: model)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func meetingSetup(compact: Bool) -> some View {
    VStack(spacing: 0) {
      Spacer(minLength: compact ? 6 : 14)
      if needsSetup {
        TranscriptionSetup(model: model).padding(.bottom, 16)
      }
      Text("Record audio from").font(.system(size: 24, weight: .semibold)).tracking(-0.7)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 3)
      VStack(spacing: 0) {
        sourceRow(.mic, title: "Microphone", icon: "mic", compact: compact) {
          if permission == .denied || permission == .restricted {
            Text("Access off")
          } else if missingInput {
            Text("Unavailable")
          } else if model.microphones.isEmpty && model.dictationInput == nil {
            Button("Check devices again", systemImage: "arrow.clockwise") {
              model.refreshDevices()
            }
            .buttonStyle(.plain)
          } else {
            microphoneMenu
          }
        }
        Divider().padding(.leading, 41).padding(.trailing, 3)
        sourceRow(.system, title: "This Mac", icon: "speaker.wave.2", compact: compact) {
          Button {
            showingOutput = true
          } label: {
            HStack(spacing: 6) {
              Text("All apps and alerts")
              chevron
            }.contentShape(Rectangle())
          }
          .buttonStyle(.plain).help("System audio details")
          .popover(isPresented: $showingOutput) {
            VStack(alignment: .leading, spacing: 10) {
              if let output = model.selection?.output {
                LabeledContent("Output", value: output.name)
              }
              Text("Close apps you don’t want recorded. Protected audio may be unavailable.")
              Text("If asked, allow System Audio Recording Only.")
            }.foregroundStyle(.primary).frame(width: 280).fixedSize(
              horizontal: false, vertical: true
            ).padding()
          }
        }
      }
      .padding(.horizontal, 18)
      .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 21))
      .padding(.top, compact ? 8 : 14)
      if missingInput {
        microphoneRecovery.padding(.top, 12)
      } else if model.selection?.source != model.source {
        DeviceProblem(model: model, message: model.deviceProblem ?? "No audio output is available.")
          .padding(.top, 12)
      }
      HStack {
        if !needsSetup { languageButton(fontSize: 16) }
        Spacer(minLength: 12)
        Button {
          model.presentStorage()
        } label: {
          HStack(spacing: 10) {
            Label("Saved to Library", systemImage: "folder")
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
          }.frame(minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(.system(size: 15)).foregroundStyle(.secondary)
        .help("Audio and text stay in Library until deleted. Open Storage settings.")
        .accessibilityHint("Open Storage settings")
      }
      .padding(.horizontal, 6).padding(.top, compact ? 4 : 10)
      Spacer(minLength: 4)
    }
  }

  private func meetingFooter(compact: Bool) -> some View {
    VStack(spacing: compact ? 8 : 16) {
      if missingInput || model.selection?.source != model.source {
        Text("Check your audio sources before recording.")
      } else if needsSetup {
        Text("Finish setting up transcription before recording.")
      } else {
        VStack(spacing: compact ? 2 : 5) {
          Text("Ask everyone before recording.").font(.system(size: 16, weight: .medium))
          Text("Vox won’t notify them.").font(.system(size: 15)).foregroundStyle(.secondary)
        }
      }
      Button(action: model.startMeeting) {
        HStack(spacing: 18) {
          Circle().fill(Color.voxMeetingDot).frame(width: 16, height: 16)
          Text("Start meeting")
        }
      }
      .voxAction(primary: true, height: compact ? 52 : 60).frame(maxWidth: 364)
      .disabled(
        model.busy != nil || needsSetup || missingInput || model.selection?.source != model.source
      )
    }
    .multilineTextAlignment(.center)
    .padding(.top, compact ? 6 : 12)
    .padding(.bottom, compact ? 12 : 22)
  }

  private func sourceRow<Detail: View>(
    _ track: InputTrack, title: String, icon: String, compact: Bool,
    @ViewBuilder detail: () -> Detail
  ) -> some View {
    let onlySource: AudioSource = track == .mic ? .mic : .system
    let last = model.source == onlySource
    let enabled = Binding(
      get: { track.included(in: model.source) },
      set: { on in
        if on && !track.included(in: model.source) {
          model.source = .both
        } else if !on && model.source == .both {
          model.source = track == .mic ? .system : .mic
        }
      })
    return HStack(spacing: 14) {
      Image(systemName: icon).font(.system(size: 20)).frame(width: 26).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 17, weight: .semibold)).accessibilityHidden(true)
        detail().font(.system(size: 15)).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Toggle(title, isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.regular).tint(
        .green
      )
      .disabled(last)
      .help(last ? "Turn on the other source first" : "Record audio from \(title)")
      .accessibilityHint(last ? "Turn on the other source first" : "")
    }.frame(minHeight: compact ? 60 : 68)
  }

  private var retention: some View {
    let text =
      !model.saveDictations
      ? "Not saved to Library"
      : model.keepDictationAudio ? "Audio and text saved in Library" : "Text saved in Library"
    return Button {
      model.presentStorage()
    } label: {
      HStack(spacing: 12) {
        Label(text, systemImage: model.saveDictations ? "internaldrive" : "lock")
        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
      }.frame(minHeight: 30).contentShape(Rectangle())
    }
    .buttonStyle(.plain).font(.system(size: 15)).foregroundStyle(.secondary)
    .accessibilityHint("Open Storage settings")
    .help(
      model.saveDictations
        ? "Open Storage settings"
        : "Cleared on replacement, dismissal or quit. Open Storage settings.")
  }
}

extension View {
  fileprivate func keyCap() -> some View {
    font(.system(size: 14, weight: .medium))
      .frame(width: 26, height: 24)
      .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.15)))
  }
}

private struct ModeSwitch: View {
  @Binding var meeting: Bool
  @Environment(\.layoutDirection) private var direction
  @FocusState private var focused: Bool?
  @State private var hovered: Bool?
  var motion = VoxMotion()

  private static let width: CGFloat = 266
  private static let height: CGFloat = 48
  private static let inset: CGFloat = 4
  private static let lensWidth: CGFloat = 127
  private static let lensHeight = height - inset * 2

  var body: some View {
    ZStack {
      Capsule()
        .fill(.secondary.opacity(0.10))
        .allowsHitTesting(false)
      lens
      HStack(spacing: 0) {
        option("Dictation", icon: "mic", mode: false)
        option("Meeting", icon: "person.2", mode: true)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(width: Self.width, height: Self.height)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Recording mode")
  }

  private var lensOffset: CGFloat {
    let travel = Self.width / 2 - Self.inset - Self.lensWidth / 2
    let trailing = meeting != (direction == .rightToLeft)
    return trailing ? travel : -travel
  }

  @ViewBuilder private var lens: some View {
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        Color.clear
          .frame(width: Self.lensWidth, height: Self.lensHeight)
          .glassEffect(.regular.interactive(), in: Capsule())
          .offset(x: lensOffset)
          .animation(motion.reduced ? nil : motion.selection, value: meeting)
      } else {
        fallbackLens
      }
    #else
      fallbackLens
    #endif
  }

  private var fallbackLens: some View {
    Capsule()
      .fill(Color(nsColor: .controlBackgroundColor))
      .frame(width: Self.lensWidth, height: Self.lensHeight)
      .offset(x: lensOffset)
      .animation(motion.reduced ? nil : motion.selection, value: meeting)
  }

  private func option(_ title: String, icon: String, mode: Bool) -> some View {
    let selected = meeting == mode
    return Button {
      choose(mode)
    } label: {
      Label(title, systemImage: icon)
        .font(.system(size: 15, weight: selected ? .semibold : .medium))
        .lineLimit(1)
        .foregroundStyle(selected ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
          if hovered == mode && !selected {
            Capsule().fill(.primary.opacity(0.06)).padding(Self.inset)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focused($focused, equals: mode)
    .onHover { over in
      if over {
        hovered = mode
      } else if hovered == mode {
        hovered = nil
      }
    }
    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
      let forward: Bool
      if press.key == .leftArrow {
        forward = direction == .rightToLeft
      } else if press.key == .rightArrow {
        forward = direction != .rightToLeft
      } else {
        forward = press.key == .downArrow
      }
      choose(forward, moveFocus: true)
      return .handled
    }
    .accessibilityLabel(title)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func choose(_ target: Bool, moveFocus: Bool = false) {
    if moveFocus { focused = target }
    guard meeting != target else { return }
    meeting = target
  }
}

private struct DialButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  @State private var hovering = false
  private var motion = VoxMotion()

  func makeBody(configuration: Configuration) -> some View {
    let pressed = enabled && configuration.isPressed
    let highlighted = enabled && hovering
    configuration.label
      .brightness(pressed ? -0.09 : highlighted ? 0.06 : 0)
      .scaleEffect(motion.reduced ? 1 : pressed ? 0.96 : highlighted ? 1.025 : 1)
      .opacity(enabled ? 1 : 0.45)
      .animation(motion.selection, value: highlighted)
      .animation(motion.selection, value: pressed)
      .onHover { hovering = $0 }
  }
}

private struct DictationDial: View {
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    GeometryReader { area in
      let outer = min(area.size.width, area.size.height)
      let bezel = outer * 146 / 186
      let face = outer * 118 / 186
      let gap = face + 6
      ZStack {
        Canvas { context, bounds in
          let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
          let radius = min(bounds.width, bounds.height) / 2
          for index in 0..<72 {
            let major = index.isMultiple(of: 6)
            let inner = radius * (major ? 83.0 / 93.0 : 82.68 / 93.0)
            let tip = radius * (major ? 1.0 : 89.16 / 93.0)
            let angle = Double(index) * 5 * .pi / 180
            let direction = CGPoint(x: sin(angle), y: -cos(angle))
            var path = Path()
            path.move(
              to: CGPoint(x: center.x + direction.x * inner, y: center.y + direction.y * inner))
            path.addLine(
              to: CGPoint(x: center.x + direction.x * tip, y: center.y + direction.y * tip))
            context.stroke(
              path,
              with: .color(.primary.opacity(major ? 0.36 : 0.13)),
              style: StrokeStyle(lineWidth: major ? 1.6 : 1.45, lineCap: .round)
            )
          }
        }
        Circle()
          .fill(.primary.opacity(scheme == .dark ? 0.08 : 0.055))
          .frame(width: bezel, height: bezel)
        Circle()
          .fill(Color.white.opacity(scheme == .dark ? 0.16 : 0.95))
          .frame(width: gap, height: gap)
        mic(size: face)
      }
    }
  }

  @ViewBuilder private func mic(size: CGFloat) -> some View {
    let face = Image(systemName: "mic.fill")
      .font(.system(size: size * 0.39))
      .foregroundStyle(Color.voxInkOnLight)
      .frame(width: size, height: size)
    #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        face.glassEffect(.regular.tint(Color.voxDial).interactive(), in: Circle())
      } else {
        face.background(Color.voxDial, in: Circle())
      }
    #else
      face.background(Color.voxDial, in: Circle())
    #endif
  }
}
