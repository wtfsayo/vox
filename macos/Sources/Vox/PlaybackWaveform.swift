import AVFoundation
import Accelerate

// Keep a fixed-size energy envelope, never the decoded recording. Use the asset's
// presentation timeline so leading gaps in a movie stay aligned with the player.
struct PlaybackWaveform {
  private static let rate = 8_000.0
  private static let binCount = 256
  private var energy = [Float](repeating: 0, count: binCount)
  private let framesPerBin: Double
  private var remainingFrames: Int

  private init(duration: Double) {
    let frames = duration * Self.rate
    framesPerBin = frames / Double(Self.binCount)
    remainingFrames = Int(frames.rounded(.up)) + Int(Self.rate)
  }

  // Nonisolated async work inherits SwiftUI task cancellation, not the main actor.
  static func read(asset: AVURLAsset, duration: Double) async throws -> [Float]? {
    guard duration > 0, duration <= 2 * 60 * 60,
      let track = try await asset.loadTracks(withMediaType: .audio).first
    else { return nil }
    try Task.checkCancellation()
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderAudioMixOutput(
      audioTracks: [track],
      audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
      ])
    guard reader.canAdd(output) else { return nil }
    defer { if reader.status == .reading { reader.cancelReading() } }
    var waveform = PlaybackWaveform(duration: duration)
    #if compiler(>=6.2)
      if #available(macOS 26, *) {
        let provider = reader.outputProvider(for: output)
        try reader.start()
        while let buffer = try await provider.next() {
          try Task.checkCancellation()
          try buffer.withUnsafeSampleBuffer { try waveform.append($0) }
        }
      } else {
        try waveform.readLegacy(reader, output)
      }
    #else
      try waveform.readLegacy(reader, output)
    #endif
    guard reader.status == .completed, let peak = waveform.energy.max(), peak > 0 else {
      return nil
    }
    return waveform.energy.map { sqrt($0 / peak) }
  }

  @available(macOS, obsoleted: 26)
  private mutating func readLegacy(_ reader: AVAssetReader, _ output: AVAssetReaderOutput) throws {
    output.alwaysCopiesSampleData = false
    reader.add(output)
    guard reader.startReading() else { return }
    while let buffer = output.copyNextSampleBuffer() {
      try Task.checkCancellation()
      try append(buffer)
    }
  }

  private mutating func append(_ sample: CMSampleBuffer) throws {
    let count = sample.numSamples
    guard count > 0 else { return }
    let start = sample.presentationTimeStamp.seconds * Self.rate
    guard count <= remainingFrames, start.isFinite, start > -Double(count),
      start < framesPerBin * Double(Self.binCount)
    else { throw CocoaError(.fileReadCorruptFile) }
    remainingFrames -= count
    try sample.withAudioBufferList { buffers, _ in
      guard buffers.count == 1, buffers[0].mNumberChannels == 1,
        buffers[0].mDataByteSize == count * MemoryLayout<Float>.size,
        let samples = buffers[0].mData?.assumingMemoryBound(to: Float.self)
      else { throw CocoaError(.fileReadCorruptFile) }
      var offset = max(0, Int(ceil(-start)))
      while offset < count {
        let bin = Int((start + Double(offset)) / framesPerBin)
        guard bin < Self.binCount else { break }
        let boundary = Int(ceil(Double(bin + 1) * framesPerBin - start))
        let end = min(count, max(offset + 1, boundary))
        var sum: Float = 0
        vDSP_svesq(samples + offset, 1, &sum, vDSP_Length(end - offset))
        energy[bin] += sum
        guard energy[bin].isFinite else { throw CocoaError(.fileReadCorruptFile) }
        offset = end
      }
    }
  }
}
