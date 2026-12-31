import AVFoundation
import Foundation

struct NoAudioSamples: LocalizedError, Sendable {
  var errorDescription: String? {
    "No audio samples were saved. Check audio access and the selected devices."
  }
}

struct CaptureError: LocalizedError, Sendable {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum InputTrack: String, Codable, CaseIterable, Sendable {
  case mic, system

  var label: String { self == .mic ? "Microphone" : "System audio" }
  func included(in source: AudioSource) -> Bool {
    source == .both || source.rawValue == rawValue
  }

  func file(in directory: URL) -> URL {
    directory.appendingPathComponent(rawValue + ".s16le")
  }
}

private let rate = 16_000
private let maxFrames = (Int(UInt32.max) - 36) / 2

private func clock(_ frames: Int) -> String {
  let seconds = frames / rate
  return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

private struct Manifest: Codable, Sendable {
  let source: AudioSource
  var elapsedFrames = 0
  var warnings: [String] = []
  var finished = false

  func save(in directory: URL) throws {
    try JSONEncoder().encode(self).write(
      to: directory.appendingPathComponent("capture.json"), options: .atomic)
  }
}

// Each file starts at session time zero. Sparse holes are silence, so even an
// interrupted write can be recovered without trusting a container's length field.
private final class PCMTrack {
  let file: FileHandle
  var frames = 0
  var lastArrival: Double?
  var level = 0.0
  var audible = false
  var failure: String?
  private var converter: AVAudioConverter?
  private var converted: AVAudioPCMBuffer?

  init(_ url: URL) throws {
    try Data().write(to: url, options: .withoutOverwriting)
    file = try FileHandle(forWritingTo: url)
  }

  func reset() {
    converter = nil
    converted = nil
    lastArrival = nil
    level = 0
  }

  func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
    let invalid = CaptureError("Cannot convert this audio format.")
    if converter == nil {
      guard
        let format = AVAudioFormat(
          commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
          channels: 1, interleaved: false),
        let next = AVAudioConverter(from: input.format, to: format)
      else { throw invalid }
      next.downmix = input.format.channelCount > 1
      next.dither = false
      next.primeMethod = .none
      converter = next
    }
    guard let converter, input.format == converter.inputFormat,
      (8_000...384_000).contains(input.format.sampleRate)
    else { throw invalid }
    let capacity =
      AVAudioFrameCount(ceil(Double(input.frameLength) * Double(rate) / input.format.sampleRate))
      + 512
    if (converted?.frameCapacity ?? 0) < capacity {
      converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)
    }
    guard let converted else { throw invalid }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: converted, error: &error) { _, state in
      if supplied {
        state.pointee = .noDataNow
        return nil
      }
      supplied = true
      state.pointee = .haveData
      return input
    }
    if let error { throw error }
    guard status != .error else { throw invalid }
    return converted
  }
}

// Confined to the writer queue. Host timestamps map to one timeline for both
// devices; only time spent with the inputs running advances that timeline.
final class RecordingJournal {
  let directory: URL
  private var manifest: Manifest
  private var tracks: [InputTrack: PCMTrack] = [:]
  private var started: Double?
  private var base = 0
  private var checkpoint = 0
  private var closed = false

  init(directory: URL, source: AudioSource) throws {
    self.directory = directory
    manifest = Manifest(source: source)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    for id in InputTrack.allCases where id.included(in: source) {
      tracks[id] = try PCMTrack(id.file(in: directory))
    }
    try manifest.save(in: directory)
  }

  func active(_ id: InputTrack) -> Bool {
    guard let track = tracks[id] else { return false }
    return track.failure == nil
  }

  var exhausted: Bool { !tracks.values.contains { $0.failure == nil } }

  func resume(at now: Double) {
    started = now
    base = manifest.elapsedFrames
    for track in tracks.values { track.reset() }
  }

  private func position(_ time: Double) -> Int {
    guard let started else { return manifest.elapsedFrames }
    return min(maxFrames, base + Int(((time - started) * Double(rate)).rounded()))
  }

  func pause(at end: Double) {
    guard started != nil else { return }
    manifest.elapsedFrames = max(position(end), tracks.values.map(\.frames).max() ?? 0, base)
    started = nil
    persist()
  }

  private func persist() {
    do { try manifest.save(in: directory) } catch {
      let warning = "Could not update recording details. Check free disk space."
      if !manifest.warnings.contains(warning) { manifest.warnings.append(warning) }
    }
  }

  func lose(_ id: InputTrack, reason: String) {
    guard let track = tracks[id], track.failure == nil else { return }
    track.failure = reason
    track.level = 0
    manifest.warnings.append("\(id.label) missing from \(clock(track.frames)). \(reason)")
    persist()
  }

  func append(_ id: InputTrack, buffer: AVAudioPCMBuffer, timestamp: Double, arrival: Double) {
    guard started != nil, let track = tracks[id], track.failure == nil else { return }
    guard timestamp.isFinite, timestamp >= arrival - 60, timestamp <= arrival + 2 else {
      lose(id, reason: "Invalid audio clock.")
      return
    }
    do {
      let pcm = try track.convert(buffer)
      track.lastArrival = arrival
      guard let samples = pcm.int16ChannelData?[0], pcm.frameLength > 0 else { return }
      let expected = max(track.frames, base)
      let target = position(timestamp)
      let start = abs(target - expected) > rate / 200 ? target : expected
      let skip = max(0, expected - start)
      let offset = max(expected, start)
      let count = min(Int(pcm.frameLength) - skip, maxFrames - offset)
      guard count > 0 else { return }
      if offset > track.frames {
        try track.file.seek(toOffset: UInt64(offset * 2))
        if offset - expected > rate / 4, manifest.warnings.count < 100 {
          manifest.warnings.append(
            "\(id.label) missing from \(clock(expected)) to \(clock(offset)).")
        }
      }
      let slice = UnsafeBufferPointer(start: samples.advanced(by: skip), count: count)
      try track.file.write(contentsOf: UnsafeRawBufferPointer(slice))
      track.frames = offset + count
      var peak = 0
      for sample in slice { peak = max(peak, abs(Int(sample))) }
      track.level = max(track.level, Double(peak) / 32768)
      track.audible = track.audible || peak > 0
    } catch {
      lose(id, reason: error.localizedDescription)
    }
  }

  func status(at now: Double) -> AudioStatus {
    let elapsed = max(base, position(now))
    var status = AudioStatus(elapsed: Double(elapsed) / Double(rate))
    for (id, track) in tracks {
      if let started, active(id) {
        if elapsed == maxFrames {
          lose(id, reason: "Reached the WAV duration limit.")
        } else if now - (track.lastArrival ?? started) >= 5 {
          lose(
            id,
            reason: id == .system
              ? "No data. Check System Audio Recording access." : "No data. Check Sound > Input.")
        }
      }
      let message: String
      if let failure = track.failure {
        message = failure
      } else if started == nil {
        message = "Paused"
      } else if track.lastArrival == nil {
        message = "Waiting for audio"
      } else if now - (track.lastArrival ?? now) > 0.5 {
        message = "Stalled"
      } else {
        message = track.level > 0 ? "Receiving audio" : "Silent"
      }
      let level = started == nil ? 0 : track.level
      if id == .mic {
        status.micLevel = level
        status.micStatus = message
        if track.failure != nil { status.micLostAt = clock(track.frames) }
      } else {
        status.systemLevel = level
        status.systemStatus = message
        if track.failure != nil { status.systemLostAt = clock(track.frames) }
      }
      track.level = 0
    }
    if elapsed - checkpoint >= rate * 5 {
      checkpoint = elapsed
      manifest.elapsedFrames = elapsed
      persist()
    }
    status.warnings = manifest.warnings
    return status
  }

  func close(at now: Double) throws {
    guard !closed else { return }
    closed = true
    pause(at: now)
    var failure: Error?
    for (id, track) in tracks {
      if !track.audible && track.failure == nil {
        manifest.warnings.append("\(id.label) was silent.")
      }
      do { try track.file.synchronize() } catch { failure = error }
      do { try track.file.close() } catch { failure = error }
    }
    manifest.finished = failure == nil
    try manifest.save(in: directory)
    if let failure { throw failure }
  }

  static func publish(directory: URL) throws -> AudioResult {
    let manager = FileManager.default
    let destination = directory.appendingPathComponent("recording.wav")
    let stage = directory.appendingPathComponent("mix.partial")
    let metadata = directory.appendingPathComponent("capture.json")
    var info = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: metadata))
    let inputs = InputTrack.allCases.filter { $0.included(in: info.source) }
    if !manager.fileExists(atPath: destination.path) {
      var files: [FileHandle] = []
      defer { for file in files { try? file.close() } }
      var longest = 0
      for id in inputs {
        let url = id.file(in: directory)
        guard manager.fileExists(atPath: url.path) else {
          info.warnings.append("\(id.label) file is missing.")
          continue
        }
        let file = try FileHandle(forReadingFrom: url)
        files.append(file)
        let bytes = try file.seekToEnd()
        try file.seek(toOffset: 0)
        longest = max(longest, Int(bytes / 2))
      }
      guard longest > 0 else { throw NoAudioSamples() }
      let frames = max(longest, info.elapsedFrames)
      guard frames <= maxFrames else {
        throw CaptureError("Recording exceeds the WAV duration limit.")
      }
      if !info.finished {
        info.warnings.append("Recording interrupted. Some audio may be missing.")
      }
      if manager.fileExists(atPath: stage.path) {
        guard try stage.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
          throw CaptureError("Cannot create the temporary mix. Check the recording folder.")
        }
        try manager.removeItem(at: stage)
      }
      do {
        try writeMix(files, frames: frames, to: stage)
        info.finished = true
        try info.save(in: directory)
        try manager.moveItem(at: stage, to: destination)
      } catch {
        // A partial mix can occupy all remaining space. The raw inputs
        // stay intact until the complete WAV has been renamed.
        try? manager.removeItem(at: stage)
        throw error
      }
    }
    // A retry may find a previously published file. Never remove the only
    // usable tracks if that file has since been damaged or replaced.
    let recording = try AVAudioFile(forReading: destination)
    guard recording.length > 0, recording.processingFormat.channelCount == 1,
      recording.processingFormat.sampleRate == Double(rate)
    else {
      throw CaptureError("The saved WAV is unreadable. Keep the recording folder for recovery.")
    }
    for url in inputs.map({ $0.file(in: directory) }) + [stage]
    where manager.fileExists(atPath: url.path) {
      do {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
          continue
        }
        try manager.removeItem(at: url)
      } catch { info.warnings.append("Could not remove \(url.lastPathComponent) after saving.") }
    }
    return AudioResult(url: destination, warnings: info.warnings)
  }

  private static func writeMix(_ inputs: [FileHandle], frames: Int, to url: URL) throws {
    let bytes = UInt32(frames * 2)
    var header = Data("RIFF".utf8)
    func field<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
    }
    field(bytes + 36)
    header.append(contentsOf: "WAVEfmt ".utf8)
    field(UInt32(16))
    field(UInt16(1))
    field(UInt16(1))
    field(UInt32(rate))
    field(UInt32(rate * 2))
    field(UInt16(2))
    field(UInt16(16))
    header.append(contentsOf: "data".utf8)
    field(bytes)
    try header.write(to: url, options: .withoutOverwriting)
    let output = try FileHandle(forWritingTo: url)
    try output.seekToEnd()
    var block = [Int16](repeating: 0, count: 8192)
    var remaining = frames
    while remaining > 0 {
      let count = min(remaining, block.count)
      try block.withUnsafeMutableBufferPointer { mixed in
        mixed.update(repeating: 0)
        for input in inputs {
          guard let chunk = try input.read(upToCount: count * 2) else { continue }
          chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<(raw.count / 2) {
              let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
              mixed[i] = Int16(clamping: Int(mixed[i]) + Int(sample))
            }
          }
        }
        try output.write(
          contentsOf: UnsafeRawBufferPointer(start: mixed.baseAddress, count: count * 2))
      }
      remaining -= count
    }
    try output.synchronize()
    try output.close()
  }
}
