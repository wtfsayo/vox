import Charts
import SwiftUI

struct RecorderSignal {
  let level: Double
  let track: InputTrack
  let detail: String
  let loss: String?

  init(track: InputTrack, audio: AudioStatus, phase: CapturePhase) {
    self.track = track
    loss = track == .mic ? audio.micLostAt : audio.systemLostAt
    let message = track == .mic ? audio.micStatus : audio.systemStatus
    detail = phase == .recording || loss != nil ? message : phase.descriptionForRecorder
    level =
      phase == .recording && loss == nil && message != "Stalled"
      ? (track == .mic ? audio.micLevel : audio.systemLevel) : 0
  }

  var showsTrace: Bool { loss == nil && (detail == "Receiving audio" || detail == "Silent") }
  var failed: Bool { loss != nil || detail == "Stalled" }
  var issue: String? {
    if let loss { return detail.isEmpty ? "Lost at \(loss)" : "Lost at \(loss). \(detail)" }
    return detail == "Stalled" ? detail : nil
  }

  var failure: String? {
    if let loss { return "\(track.label) lost at \(loss)" }
    return detail == "Stalled" ? "\(track.label) stalled" : nil
  }
}

struct RecorderSignals {
  let mic: RecorderSignal?
  let system: RecorderSignal?
  private let phase: CapturePhase

  init(audio: AudioStatus, source: AudioSource, phase: CapturePhase) {
    self.phase = phase
    mic = source == .system ? nil : RecorderSignal(track: .mic, audio: audio, phase: phase)
    system = source == .mic ? nil : RecorderSignal(track: .system, audio: audio, phase: phase)
  }

  var level: Double { max(mic?.level ?? 0, system?.level ?? 0) }
  var showsTrace: Bool { mic?.showsTrace == true || system?.showsTrace == true }

  var warning: SourceWarning? {
    guard phase == .recording || phase == .paused else { return nil }
    if let mic, mic.failed { return SourceWarning(failed: mic, other: system) }
    if let system, system.failed { return SourceWarning(failed: system, other: mic) }
    return nil
  }
}

extension AudioStatus {
  func sourceWarning(for source: AudioSource, phase: CapturePhase) -> SourceWarning? {
    RecorderSignals(audio: self, source: source, phase: phase).warning
  }
}

struct SourceWarning {
  let failed: RecorderSignal
  let other: RecorderSignal?

  var remaining: String? {
    guard let other, !other.failed else { return nil }
    if other.showsTrace { return "\(other.track.label) is still recording" }
    if other.detail == "Paused" { return "\(other.track.label) is paused" }
    return "Waiting for \(other.track.label.lowercased())"
  }

  var announcement: String {
    [failed.failure, other?.failure, remaining].compactMap { $0 }.joined(separator: ". ")
  }

  var explanation: String {
    [failed, other].compactMap { signal -> String? in
      guard let signal, signal.loss != nil, !signal.detail.isEmpty else { return nil }
      return other?.loss == nil ? signal.detail : "\(signal.track.label): \(signal.detail)"
    }.joined(separator: "\n")
  }
}

struct RecorderDisplay: View {
  @ObservedObject var model: AppModel
  let reduceMotion: Bool
  @State private var showingSources = false

  var body: some View {
    GeometryReader { area in
      let compact = area.size.height < 500
      let signals = RecorderSignals(
        audio: model.audio, source: model.capturedSource, phase: model.phase)
      let warning = signals.warning
      let paused = model.phase == .paused
      let tight = compact && warning != nil
      VStack(spacing: 0) {
        GeometryReader { viewport in
          ScrollView {
            VStack(spacing: 0) {
              Spacer(minLength: compact ? 8 : 12)
              if paused || warning == nil {
                phaseLabel
              }
              if let warning {
                sourceAlert(warning)
                  .padding(.top, paused ? 6 : 0)
              }
              let time = playbackTime(model.audio.elapsed)
              Text(time)
                .font(.system(size: tight ? 52 : compact ? 64 : 80, weight: .medium))
                .monospacedDigit().tracking(-1.25)
                .lineLimit(1).minimumScaleFactor(0.55)
                .accessibilityLabel("Elapsed time \(time)")
                .padding(.top, compact ? 4 : 8)
              Group {
                if reduceMotion {
                  PeakMeter(level: signals.level).frame(height: 16)
                } else {
                  LevelHistory(level: signals.level, elapsed: model.audio.elapsed, color: .voxCoral)
                    .mask(
                      LinearGradient(
                        colors: [.black.opacity(0.2), .black, .black, .black.opacity(0.2)],
                        startPoint: .leading, endPoint: .trailing))
                }
              }
              .frame(height: tight ? 44 : compact ? 70 : 104)
              .grayscale(paused ? 1 : 0)
              .opacity(paused ? 0.55 : 1)
              .padding(.top, tight ? 4 : compact ? 10 : 26)
              .accessibilityLabel("Audio level")
              .accessibilityHidden(paused)
              Spacer(minLength: compact ? 8 : 12)
            }
            .frame(maxWidth: 540)
            .padding(.horizontal, 28)
            .padding(.bottom, compact ? 0 : 11)
            .frame(maxWidth: .infinity, minHeight: viewport.size.height)
          }
          .scrollBounceBehavior(.basedOnSize)
        }
        sourceSummary(signals)
          .padding(.bottom, compact ? 6 : 14)
        actions
          .frame(maxWidth: 386)
          .padding(.horizontal, 24)
          .padding(.vertical, compact ? 12 : 18)
          .padding(.bottom, compact ? 0 : 17)
      }
    }
  }

  private var phaseLabel: some View {
    let paused = model.phase == .paused
    return HStack(spacing: 8) {
      if model.phase == .recording {
        Circle().fill(Color.voxCoral).frame(width: 10, height: 10).accessibilityHidden(true)
      } else if paused {
        Image(systemName: "pause.circle.fill").accessibilityHidden(true)
      }
      Text(model.phase.descriptionForRecorder)
    }
    .font(.system(size: paused ? 22 : 16, weight: paused ? .semibold : .medium))
    .frame(minHeight: 28)
  }

  private func sourceAlert(_ warning: SourceWarning) -> some View {
    VStack(spacing: 3) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange).accessibilityHidden(true)
        VStack(spacing: 2) {
          if let failure = warning.failed.failure { Text(failure) }
          if let failure = warning.other?.failure { Text(failure) }
        }
      }
      .font(.system(size: 17, weight: .semibold)).monospacedDigit()
      if let remaining = warning.remaining { Text(remaining).font(.title3) }
      let explanation = warning.explanation
      if !explanation.isEmpty {
        Text(explanation).font(.body).foregroundStyle(.secondary)
      }
      Text(recoveryAdvice(warning)).font(.body)
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }

  private func recoveryAdvice(_ warning: SourceWarning) -> String {
    if warning.failed.loss != nil || warning.other?.loss != nil {
      return "Check the source, then start a new recording."
    }
    if warning.other?.failed == true { return "Check your Mac’s sound input and output." }
    return warning.failed.track == .mic
      ? "Check your microphone in Sound settings."
      : "Check your Mac’s output in Sound settings."
  }

  private func sourceSummary(_ signals: RecorderSignals) -> some View {
    Button {
      showingSources = true
    } label: {
      HStack(spacing: 8) {
        if let mic = signals.mic {
          Label("Microphone", systemImage: mic.failed ? "mic.slash" : "mic")
        }
        if model.capturedSource == .both { Divider().frame(height: 14) }
        if let system = signals.system {
          Label("This Mac", systemImage: system.failed ? "speaker.slash" : "speaker.wave.2")
        }
        Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(
          .secondary)
      }
      .font(.system(size: 15, weight: .medium))
      .lineLimit(1).minimumScaleFactor(0.9)
      .padding(.horizontal, 10).frame(width: 270, height: 44)
      .voxGlass(radius: 22, interactive: true).contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .help("Show audio levels and source details")
    .accessibilityValue(signals.warning?.announcement ?? "")
    .accessibilityHint("Show audio levels and source details")
    .popover(isPresented: $showingSources) { SourceDetails(model: model) }
  }

  private var actions: some View {
    HStack(spacing: 12) {
      if model.phase == .starting {
        Button(action: model.stop) { Label("Cancel recording", systemImage: "xmark") }
          .voxAction(primary: false, height: 62)
          .keyboardShortcut(.return, modifiers: .command)
      } else {
        Group {
          if model.isMeeting {
            let paused = model.phase == .paused
            Button(action: model.togglePause) {
              Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
            }
          } else {
            Button(action: model.discardRecording) { Label("Discard…", systemImage: "trash") }
          }
        }
        .voxAction(primary: false, height: 62)
        .frame(maxWidth: 143)
        Button(action: model.stop) {
          Label {
            Text(model.isMeeting ? "Stop and save" : "Stop")
          } icon: {
            Image(systemName: "stop.fill").foregroundStyle(Color.voxCoral)
          }
        }
        .voxAction(primary: true, height: 62)
        .keyboardShortcut(.return, modifiers: .command)
        .help("Stop recording (⌘Return)")
      }
    }
    .lineLimit(1).minimumScaleFactor(0.85)
    .disabled(model.phase == .stopping)
    .voxGlassContainer(spacing: 12)
  }
}

private struct SourceDetails: View {
  @ObservedObject var model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ForEach(InputTrack.allCases, id: \.self) { track in
        if track.included(in: model.capturedSource) {
          let signal = RecorderSignal(track: track, audio: model.audio, phase: model.phase)
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Label(track.label, systemImage: track == .mic ? "mic" : "speaker.wave.2").fontWeight(
                .medium)
              Spacer()
              if signal.issue == nil {
                Text(signal.detail.isEmpty ? model.phase.descriptionForRecorder : signal.detail)
                  .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
              }
            }
            if let issue = signal.issue { Text(issue).foregroundStyle(.secondary) }
            PeakMeter(level: signal.level).accessibilityLabel("\(track.label) level")
          }
        }
      }
      if model.isMeeting && (model.phase == .recording || model.phase == .paused) {
        Divider()
        Button(
          "Discard meeting…", systemImage: "trash", role: .destructive,
          action: model.discardRecording)
      }
    }.frame(width: 294).fixedSize(horizontal: false, vertical: true).padding(18)
  }
}

private func meterPosition(_ level: Double) -> Double {
  level > 0 ? min(1, max(0, 1 + 20 * log10(level) / 48)) : 0
}

// Sample the recorder's peaks, not display refreshes. A pause freezes the trace.
struct LevelHistory: View {
  let level: Double
  let elapsed: Double
  let color: Color
  var compact = false
  @State private var peaks = Array(repeating: 0.0, count: 60)
  @State private var next = 0

  var body: some View {
    let count = compact ? 16 : peaks.count
    Chart(0..<count, id: \.self) { index in
      let peak = peaks[(next + peaks.count - count + index) % peaks.count]
      let height = max(compact ? 0.1 : 0.025, peak)
      BarMark(
        x: .value("Sample", index), yStart: .value("Low", -height),
        yEnd: .value("High", height), width: .fixed(compact ? 2 : 4)
      )
      .cornerRadius(3)
      .foregroundStyle(
        peak > 0.95 && !compact
          ? Color.orange : peak > 0 ? color : Color.secondary.opacity(compact ? 0.8 : 0.3))
    }
    .chartXScale(domain: -1...count)
    .chartYScale(domain: -1.0...1.0)
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .onChange(of: elapsed, initial: true) { _, _ in
      peaks[next] = compact ? meterPosition(level) : level.squareRoot()
      next = (next + 1) % peaks.count
    }
    .accessibilityElement()
    .accessibilityValue(Text(level, format: .percent.precision(.fractionLength(0))))
  }
}

struct PeakMeter: View {
  let level: Double

  var body: some View {
    let peak = meterPosition(level)
    Gauge(value: peak) { EmptyView() }
      .gaugeStyle(.linearCapacity)
      .tint(peak > 0.95 ? Color.orange : Color.voxCoral)
      .accessibilityValue(Text(level, format: .percent.precision(.fractionLength(0))))
  }
}
