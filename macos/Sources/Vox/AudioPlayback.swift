import AVFoundation
import SwiftUI

struct AudioPlayback: View {
  let url: URL
  @Binding var error: String?
  let compact: Bool

  @State private var player: AVPlayer?
  @State private var duration = 0.0
  @State private var position = 0.0
  @State private var playing = false
  @State private var hovering = false
  @State private var waveform: [Float]?
  @GestureState private var preview: Double?
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    // Keep the open task attached through loading, playback and failure.
    ZStack {
      if let player {
        Group {
          if compact {
            controls(player)
          } else {
            controls(player)
              .padding(.leading, 15).padding(.trailing, 30)
              .frame(height: 76)
              .voxGlass(radius: 38)
          }
        }
        .onReceive(
          NotificationCenter.default.publisher(
            for: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem)
        ) { _ in
          playing = false
          position = duration
        }
        .task(id: playing) {
          guard playing else { return }
          while !Task.isCancelled {
            if player.currentItem?.status == .failed {
              error =
                player.currentItem?.error?.localizedDescription ?? "Vox couldn’t play this file."
              playing = false
              self.player = nil
              return
            }
            if player.timeControlStatus == .paused {
              playing = false
              return
            }
            let seconds = player.currentTime().seconds
            if seconds.isFinite { position = min(duration, max(0, seconds)) }
            try? await Task.sleep(for: .milliseconds(50))
          }
        }
      } else if error == nil {
        ProgressView("Opening audio…").controlSize(.small)
          .frame(height: compact ? 42 : 76)
      }
    }
    .task(id: url) { await open() }
    .onDisappear {
      player?.pause()
      playing = false
    }
  }

  private func open() async {
    player?.pause()
    player = nil
    playing = false
    waveform = nil
    position = 0
    error = nil
    guard url.isFileURL else {
      error = "Choose a local audio or video file."
      return
    }
    let asset = AVURLAsset(
      url: url,
      options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
    )
    do {
      let playable = try await asset.load(.isPlayable)
      let seconds = try await asset.load(.duration).seconds
      guard !Task.isCancelled else { return }
      guard playable, seconds.isFinite, seconds > 0 else {
        error = "QuickTime can’t play this file. Open it in another player from Finder."
        return
      }
      duration = seconds
      player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
      // Seeking stays available even when decoding is slow or unsupported.
      let bars = try? await PlaybackWaveform.read(asset: asset, duration: seconds)
      if !Task.isCancelled { waveform = bars }
    } catch let failure {
      if !Task.isCancelled { error = failure.localizedDescription }
    }
  }

  private func controls(_ player: AVPlayer) -> some View {
    let diameter: CGFloat = compact ? 42 : 50
    let label = playing ? "Pause audio" : "Play audio"
    let elapsed = time(preview ?? position)
    let total = time(duration)
    return HStack(spacing: 18) {
      Button {
        toggle(player)
      } label: {
        Image(systemName: playing ? "pause.fill" : "play.fill")
          .font(.system(size: compact ? 15 : 18))
          .offset(x: playing ? 0 : 1)
          .foregroundStyle(compact ? Color.primary : (scheme == .dark ? Color.black : Color.white))
          .frame(width: diameter, height: diameter)
          .background(Color.primary.opacity(compact ? (hovering ? 0.12 : 0.055) : 1), in: Circle())
          .opacity(hovering && !compact ? 0.84 : 1)
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
      .accessibilityLabel(label).help(label)
      if !compact {
        Text(total).hidden().overlay(alignment: .leading) { Text(elapsed) }
          .fixedSize().accessibilityHidden(true)
      }
      let slider = Slider(
        value: Binding(get: { position }, set: { seek($0, in: player) }), in: 0...duration
      ) { Text("Playback position") }
      .labelsHidden()
      .accessibilityValue("\(elapsed) of \(total)")
      if let waveform {
        timeline(waveform, player: player)
          .accessibilityRepresentation { slider }
      } else {
        slider
      }
      Text(total).fixedSize().padding(.leading, 8)
        .foregroundStyle(compact ? Color.secondary : Color.primary)
        .accessibilityHidden(true)
    }
    .font(.system(size: compact ? 15 : 14, weight: .medium)).monospacedDigit()
    .onKeyPress(.space, phases: .down) { key in
      guard key.modifiers.isEmpty else { return .ignored }
      toggle(player)
      return .handled
    }
    .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
      guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
        return .ignored
      }
      seek(position + (key.key == .leftArrow ? -5 : 5), in: player)
      return .handled
    }
  }

  private func time(_ seconds: Double) -> String {
    let text = playbackTime(seconds)
    return text.hasPrefix("0") ? String(text.dropFirst()) : text
  }

  private func toggle(_ player: AVPlayer) {
    if playing {
      player.pause()
    } else {
      if position >= duration { seek(0, in: player) }
      player.play()
    }
    playing.toggle()
  }

  private func seek(_ seconds: Double, in player: AVPlayer) {
    position = min(duration, max(0, seconds))
    player.seek(
      to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
  }

  private func timeline(_ values: [Float], player: AVPlayer) -> some View {
    let progress = (preview ?? position) / duration
    let unplayed = Color.primary.opacity(
      contrast == .increased ? 0.62 : (scheme == .dark ? 0.32 : 0.44))
    let played = scheme == .dark ? Color(red: 1, green: 0.41, blue: 0.35) : Color.red
    return GeometryReader { proxy in
      Canvas { context, size in
        let count = min(values.count, max(1, Int(size.width / (compact ? 4.96 : 4.35))))
        let step = size.width / CGFloat(count)
        let width = step * 0.55
        let playhead = size.width * progress
        for index in 0..<count {
          let lower = index * values.count / count
          let upper = (index + 1) * values.count / count
          let amplitude = CGFloat(values[lower..<upper].max() ?? 0)
          let height = max(width, amplitude * (compact ? 26 : 29))
          let x = (CGFloat(index) + 0.5) * step
          let rect = CGRect(
            x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)
          context.fill(
            Path(roundedRect: rect, cornerRadius: width / 2),
            with: .color(x < playhead ? played : unplayed))
        }
        if !compact || progress > 0 {
          let rect = CGRect(x: playhead - 1, y: 0, width: 2, height: size.height)
          context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.primary))
        }
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .updating($preview) { drag, value, _ in
            value = duration * min(1, max(0, drag.location.x / max(1, proxy.size.width)))
          }
          .onEnded { drag in
            seek(duration * drag.location.x / max(1, proxy.size.width), in: player)
          })
    }
    .frame(height: compact ? 34 : 46)
    .focusable()
  }
}
