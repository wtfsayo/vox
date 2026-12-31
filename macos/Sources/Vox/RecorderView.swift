import SwiftUI

func playbackTime(_ seconds: Double) -> String {
  let total = Int(seconds)
  if total >= 3600 {
    return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
  }
  return String(format: "%02d:%02d", total / 60, total % 60)
}

extension CapturePhase {
  var descriptionForRecorder: String {
    switch self {
    case .idle: "Stopped"
    case .starting: "Starting…"
    case .recording: "Recording"
    case .paused: "Paused"
    case .stopping: "Saving…"
    }
  }
}

private struct PillHover: ViewModifier {
  enum Surface { case plain, readout, filled, stop }
  var surface: Surface = .plain
  @State private var hovered = false
  @State private var bounds = CGRect.zero
  @Environment(RecorderPointer.self) private var pointer: RecorderPointer?
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.colorScheme) private var scheme

  func body(content: Content) -> some View {
    let held = pointer?.pressed == true
    let pressed = enabled && pointer?.location.map { bounds.contains($0) } == true
    let hover = hovered && enabled && !held
    let strength = contrast == .increased ? 0.18 : 0.10
    let fill = pressed ? strength * 1.6 : hover ? strength : 0
    Group {
      switch surface {
      case .plain, .readout:
        content.background {
          Capsule().inset(by: 2)
            .fill(scheme == .dark ? Color.white : Color.black)
            .opacity(surface == .readout ? fill * 0.6 : fill)
            .allowsHitTesting(false)
        }
      case .filled:
        content.brightness(scheme == .dark ? fill : -fill)
      case .stop:
        content.brightness(pressed ? -strength : fill)
      }
    }
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      bounds = $0
    }
    .animation(reduceMotion || held ? nil : .easeOut(duration: 0.1), value: hovered)
    .onHover { hovered = $0 }
  }
}

struct RecorderView: View {
  @ObservedObject var model: AppModel
  let pointer: RecorderPointer

  @State private var hovering = false
  @State private var revealControls = false
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static func panelSize(for model: AppModel) -> CGSize {
    if model.phase == .idle { return CGSize(width: 240, height: 44) }
    return CGSize(width: 224, height: 42)
  }

  var body: some View {
    let size = Self.panelSize(for: model)
    Group {
      if model.phase != .idle {
        CaptureActions(model: model, showSecondary: revealControls || voiceOver)
          .contextMenu {
            if model.phase == .recording || model.phase == .paused {
              Button("Open recorder", systemImage: "macwindow", action: model.showRecorder)
              if model.isMeeting {
                let paused = model.phase == .paused
                Button(
                  paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill",
                  action: model.togglePause)
              }
              Button(
                model.isMeeting ? "Stop and save" : "Stop and transcribe", systemImage: "stop.fill",
                action: model.stop)
              Divider()
              Button(
                model.isMeeting ? "Discard meeting…" : "Discard dictation…", systemImage: "trash",
                action: model.discardRecording)
            }
          }
      } else {
        result
      }
    }
    .padding(.horizontal, 4)
    .frame(width: size.width, height: size.height)
    .voxGlass(radius: min(28, size.height / 2))
    .environment(pointer)
    .onHover { hovering = $0 }
    .task(id: pointer.pressed ? nil : hovering) {
      guard !pointer.pressed else { return }
      do { try await Task.sleep(for: .milliseconds(hovering ? 125 : 200)) } catch { return }
      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
        revealControls = hovering
      }
    }
  }

  private var result: some View {
    HStack(spacing: 4) {
      if let take = model.lastDictation {
        switch take.state {
        case .queued, .processing:
          ProgressView().controlSize(.small).padding(.trailing, 4)
          Text(take.state == .queued ? "Queued" : "Transcribing…").fixedSize()
          Spacer(minLength: 0)
          PillTextButton("Cancel") { model.library.cancel(take.id) }
            .help("Cancel transcription")
        case .ready, .failed, .cancelled:
          if take.state == .ready {
            Button("Copy", systemImage: "doc.on.doc") { _ = model.copyLast() }
              .buttonStyle(.borderedProminent).modifier(PillHover(surface: .filled)).disabled(
                !model.canCopyLast)
          } else {
            Label(
              take.state == .failed ? "Failed" : "Cancelled",
              systemImage: take.state == .failed
                ? "exclamationmark.triangle" : "xmark.circle")
          }
          Spacer(minLength: 0)
          PillTextButton("Review") { model.reviewDictation(take.id) }
        }
      } else {
        Text("Recording stopped")
        Spacer(minLength: 0)
      }
      Button(action: model.hideResult) {
        Image(systemName: "xmark").frame(width: 32, height: 34).contentShape(Circle())
      }
      .buttonStyle(.plain)
      .modifier(PillHover())
      .accessibilityLabel("Hide recorder")
      .help("Hide the recorder without deleting the dictation")
    }
    .padding(.leading, model.lastDictation?.state == .ready ? 4 : 10)
    .buttonStyle(.bordered).buttonBorderShape(.capsule)
    .font(.callout.weight(.medium)).lineLimit(1)
  }
}

private struct PillTextButton: View {
  let title: LocalizedStringKey
  let action: () -> Void

  init(_ title: LocalizedStringKey, action: @escaping () -> Void) {
    self.title = title
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      Text(title).fixedSize().padding(.horizontal, 14).frame(minHeight: 32).contentShape(Capsule())
    }
    .font(.callout.weight(.medium))
    .buttonStyle(.plain).modifier(PillHover())
  }
}

private struct CaptureReadout: View {
  @ObservedObject var model: AppModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let elapsed = playbackTime(model.audio.elapsed)
    let signals = RecorderSignals(
      audio: model.audio, source: model.capturedSource, phase: model.phase)
    let warning = signals.warning
    let status =
      warning?.announcement
      ?? (model.phase == .recording && !signals.showsTrace
        ? "Waiting for audio" : model.phase.descriptionForRecorder)
    return Button(action: model.showRecorder) {
      HStack(spacing: 6) {
        if let warning {
          VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
              Image(systemName: "exclamationmark.triangle.fill")
              Text(shortStatus(warning.failed))
            }
            if let other = warning.other { Text(shortStatus(other)) }
          }
          .font(.caption.weight(.medium))
          .minimumScaleFactor(0.82)
          .frame(maxWidth: .infinity)
        } else if model.phase == .recording {
          Group {
            if signals.showsTrace {
              let level = signals.level
              Group {
                if reduceMotion {
                  PeakMeter(level: level)
                } else {
                  LevelHistory(
                    level: level, elapsed: model.audio.elapsed, color: .primary, compact: true)
                }
              }
              .accessibilityLabel("Audio level")
            } else {
              Text("Waiting…").font(.caption)
            }
          }
          .minimumScaleFactor(0.85)
          .frame(maxWidth: .infinity).frame(height: 24)
        } else {
          Text("Paused").fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
        }
        VStack(spacing: 0) {
          Text(elapsed)
            .font(.system(.callout, design: .rounded, weight: .semibold))
            .monospacedDigit().fixedSize()
          if warning != nil { Text("⌘1").font(.caption).foregroundStyle(.secondary) }
        }
      }
      .padding(.horizontal, warning == nil ? 14 : 3)
      .frame(maxWidth: .infinity, minHeight: 36)
      .contentShape(Capsule())
    }
    .accessibilityLabel("Open recorder")
    .accessibilityValue("\(status). Elapsed time \(elapsed)")
    .accessibilityHint("Shows source details. In Vox, press Command 1.")
    .help(
      warning.map { "\($0.announcement)\nOpen recorder for details (⌘1 in Vox)" }
        ?? "Click to open the recorder or drag to move")
  }

  private func shortStatus(_ signal: RecorderSignal) -> String {
    let name = signal.track == .mic ? "Mic" : "Mac"
    if signal.loss != nil { return "\(name) lost" }
    if signal.failed { return "\(name) stalled" }
    if signal.showsTrace { return "\(name) live" }
    return signal.detail == "Paused" ? "\(name) paused" : "\(name) waiting"
  }
}

struct CaptureActions: View {
  @ObservedObject var model: AppModel
  var showSecondary = true

  var body: some View {
    HStack(spacing: 2) {
      if model.phase == .starting || model.phase == .stopping {
        ProgressView().controlSize(.small).frame(width: 32)
        Text(model.phase.descriptionForRecorder).font(.callout.weight(.medium))
        if model.phase == .starting {
          Spacer(minLength: 0)
          PillTextButton("Cancel", action: model.stop).padding(.trailing, 4)
        }
      } else {
        ZStack {
          if showSecondary || model.phase == .paused {
            secondary
              .labelStyle(.iconOnly).font(.system(size: 13, weight: .semibold))
              .modifier(PillHover())
              .help(
                model.isMeeting
                  ? (model.phase == .paused ? "Resume" : "Pause") : "Discard dictation…")
          } else {
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
              ForEach(0..<3, id: \.self) { _ in
                GridRow {
                  Circle()
                  Circle()
                }
              }
            }
            .frame(width: 8, height: 13).foregroundStyle(.secondary).accessibilityHidden(true)
          }
        }
        .frame(width: 36, height: 36)
        CaptureReadout(model: model).modifier(PillHover(surface: .readout))
        stop.modifier(PillHover(surface: .stop))
      }
    }
    .buttonStyle(.plain).lineLimit(1)
    .fixedSize(horizontal: false, vertical: true)
    .disabled(model.phase == .stopping)
  }

  @ViewBuilder private var secondary: some View {
    if model.isMeeting {
      let paused = model.phase == .paused
      Button(action: model.togglePause) {
        Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
          .frame(width: 36, height: 36)
          .contentShape(Rectangle())
      }
      .disabled(model.phase != .recording && !paused)
    } else {
      Button(action: model.discardRecording) {
        Label("Discard…", systemImage: "trash")
          .frame(width: 36, height: 36).contentShape(Rectangle())
      }
      .disabled(model.phase != .recording)
    }
  }

  private var stop: some View {
    Button(action: model.stop) {
      let title = model.isMeeting ? "Stop and save" : "Stop"
      Image(systemName: "stop.circle.fill")
        .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
        .font(.system(size: 27)).frame(width: 36, height: 36)
        .contentShape(Circle()).accessibilityLabel(title)
    }
    .keyboardShortcut(.return, modifiers: .command)
    .help("Stop recording (⌘Return)")
  }
}
