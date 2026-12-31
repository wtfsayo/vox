import AVFoundation
import CoreAudio

var captureTime: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

// One serial producer per input. The device owns its samples only until the
// callback returns. Never wait on the writer or retain the device's buffers.
private final class BufferPool {
  private let buffers: [AVAudioPCMBuffer]
  private let slots: DispatchSemaphore
  private let writer: DispatchQueue
  private let journal: RecordingJournal
  private let id: InputTrack
  private var index = 0
  private var failed = false

  init(_ id: InputTrack, format: AVAudioFormat, writer: DispatchQueue, journal: RecordingJournal)
    throws
  {
    self.writer = writer
    self.journal = journal
    self.id = id
    buffers = try (0..<32).map { _ in
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
        throw CaptureError("Could not allocate \(id.label) buffers.")
      }
      return buffer
    }
    slots = DispatchSemaphore(value: buffers.count)
  }

  func fail(_ message: String) {
    guard !failed else { return }
    failed = true
    writer.async { [journal, id] in journal.lose(id, reason: message) }
  }

  func submit(frames: Int, timestamp: Double, copy: (AVAudioPCMBuffer) -> Bool) {
    guard !failed, frames > 0 else { return }
    let buffer = buffers[index]
    guard frames <= Int(buffer.frameCapacity) else { return fail("Audio buffer too large.") }
    guard slots.wait(timeout: .now()) == .success else {
      return fail("Cannot write audio fast enough. Check disk space.")
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    guard copy(buffer) else {
      slots.signal()
      return fail("Audio format changed.")
    }
    index = (index + 1) % buffers.count
    let arrival = captureTime
    writer.async { [journal, id, slots] in
      journal.append(id, buffer: buffer, timestamp: timestamp, arrival: arrival)
      slots.signal()
    }
  }
}

final class MicrophoneTrack: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let session = AVCaptureSession()
  private let output = AVCaptureAudioDataOutput()
  private let io = DispatchQueue(label: "local.vox.mic", qos: .userInteractive)
  private let pool: BufferPool
  private let format: AVAudioFormat
  private let device: AVCaptureDevice

  init(endpoint: AudioEndpoint, writer: DispatchQueue, journal: RecordingJournal) throws {
    guard let device = AVCaptureDevice(uniqueID: endpoint.id), device.isConnected,
      let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)
    else {
      throw CaptureError("Microphone disconnected. Review Sound > Input.")
    }
    self.device = device
    self.format = format
    pool = try BufferPool(.mic, format: format, writer: writer, journal: journal)
    super.init()
    let input = try AVCaptureDeviceInput(device: device)
    guard session.canAddInput(input) else {
      throw CaptureError("Cannot open the selected microphone.")
    }
    session.addInput(input)
    output.audioSettings = format.settings
    guard session.canAddOutput(output) else { throw CaptureError("Cannot read microphone audio.") }
    session.addOutput(output)
    output.setSampleBufferDelegate(self, queue: io)
  }

  var connected: Bool { device.isConnected && session.isRunning }

  func start() throws {
    session.startRunning()
    guard connected else { throw CaptureError("Cannot start the microphone. Check Sound > Input.") }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard sample.isValid, sample.dataReadiness == .ready, let clock = session.synchronizationClock,
      let description = sample.formatDescription,
      let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
      stream.pointee.mFormatID == kAudioFormatLinearPCM,
      stream.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      stream.pointee.mBytesPerFrame == 4, stream.pointee.mChannelsPerFrame == 1,
      stream.pointee.mSampleRate == format.sampleRate
    else {
      return pool.fail("Microphone format changed.")
    }
    let time = CMSyncConvertTime(
      sample.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock())
    pool.submit(frames: sample.numSamples, timestamp: time.seconds) { buffer in
      CMSampleBufferCopyPCMDataIntoAudioBufferList(
        sample, at: 0, frameCount: Int32(buffer.frameLength),
        into: buffer.mutableAudioBufferList) == noErr
    }
  }

  func stop() {
    output.setSampleBufferDelegate(nil, queue: nil)
    session.stopRunning()
    io.sync {}
  }
}

final class PlaybackTrack {
  private var tap = AudioObjectID(kAudioObjectUnknown)
  private var device = AudioObjectID(kAudioObjectUnknown)
  private var proc: AudioDeviceIOProcID?
  private let io = DispatchQueue(label: "local.vox.tap", qos: .userInteractive)
  private let permission =
    "Check System Settings > Privacy & Security > Screen & System Audio Recording. Allow audio only."

  func prepare(endpoint: AudioEndpoint, writer: DispatchQueue, journal: RecordingJournal) throws {
    // Bind the tap to the approved device, never to a moving default.
    let description = CATapDescription(excludingProcesses: [], deviceUID: endpoint.id, stream: 0)
    description.name = "Vox"
    description.isPrivate = true
    description.muteBehavior = .unmuted
    guard AudioHardwareCreateProcessTap(description, &tap) == noErr else {
      throw CaptureError("Cannot open system audio. \(permission)")
    }
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioTapPropertyFormat,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var stream = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout.size(ofValue: stream))
    guard AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream) == noErr,
      let format = AVAudioFormat(streamDescription: &stream),
      format.commonFormat == .pcmFormatFloat32, stream.mBytesPerFrame > 0
    else {
      throw CaptureError("Cannot read system audio. Check Sound > Output.")
    }
    let config: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Vox",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [
          kAudioSubTapUIDKey: description.uuid.uuidString,
          kAudioSubTapDriftCompensationKey: true,
        ]
      ],
    ]
    guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &device) == noErr else {
      throw CaptureError("Cannot create the system audio device. Check Sound > Output.")
    }
    let pool = try BufferPool(.system, format: format, writer: writer, journal: journal)
    let stride = stream.mBytesPerFrame
    let result = AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { _, input, time, _, _ in
      let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
      guard let first = source.first, first.mDataByteSize > 0 else { return }
      let timestamp = CMClockMakeHostTimeFromSystemUnits(time.pointee.mHostTime).seconds
      pool.submit(frames: Int(first.mDataByteSize / stride), timestamp: timestamp) { buffer in
        let destination = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard source.count == destination.count else { return false }
        for i in source.indices {
          guard let from = source[i].mData, let to = destination[i].mData,
            source[i].mNumberChannels == destination[i].mNumberChannels,
            source[i].mDataByteSize == destination[i].mDataByteSize
          else { return false }
          memcpy(to, from, Int(source[i].mDataByteSize))
        }
        return true
      }
    }
    guard result == noErr else {
      throw CaptureError("Cannot attach system audio. Check Sound > Output.")
    }
  }

  func start() throws {
    guard let proc, AudioDeviceStart(device, proc) == noErr else {
      throw CaptureError("Cannot start system audio. \(permission)")
    }
  }

  func stop() {
    if let proc {
      AudioDeviceStop(device, proc)
      AudioDeviceDestroyIOProcID(device, proc)
      self.proc = nil
    }
    if device != kAudioObjectUnknown {
      AudioHardwareDestroyAggregateDevice(device)
      device = kAudioObjectUnknown
    }
    if tap != kAudioObjectUnknown {
      AudioHardwareDestroyProcessTap(tap)
      tap = kAudioObjectUnknown
    }
    io.sync {}
  }

  deinit { stop() }
}
