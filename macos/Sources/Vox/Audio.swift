import AVFoundation
import CoreAudio

enum AudioSource: String, CaseIterable, Codable, Sendable { case mic, system, both }

struct AudioEndpoint: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
}

struct AudioSelection: Equatable, Sendable {
  let source: AudioSource
  let microphone: AudioEndpoint?
  let output: AudioEndpoint?
  let followsDefault: Bool

  func validate(current: AudioSelection) throws {
    guard self == current else {
      throw CaptureError("Audio devices changed. Review the sources before recording.")
    }
  }

  func authorizeMicrophone(_ requestAccess: () async -> Bool) async throws {
    guard microphone != nil else { return }
    let granted = await requestAccess()
    try Task.checkCancellation()
    guard granted else { throw micPermission }
  }
}

struct AudioStatus: Sendable {
  var elapsed: Double = 0
  var micLevel: Double = 0
  var systemLevel: Double = 0
  var micStatus = ""
  var systemStatus = ""
  var micLostAt: String?
  var systemLostAt: String?
  var warnings: [String] = []
}

struct AudioResult: Sendable {
  let url: URL
  let warnings: [String]
}

private let micPermission = CaptureError(
  "Allow Vox in System Settings > Privacy & Security > Microphone.")

private func defaultOutput() throws -> AudioEndpoint {
  let unavailable = CaptureError("Select an available output in System Settings > Sound > Output.")
  var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)
  var device = AudioObjectID(kAudioObjectUnknown)
  var size = UInt32(MemoryLayout.size(ofValue: device))
  guard
    AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
    device != kAudioObjectUnknown
  else { throw unavailable }
  func property(_ selector: AudioObjectPropertySelector) throws -> String {
    address.mSelector = selector
    var value: Unmanaged<CFString>?
    size = UInt32(MemoryLayout.size(ofValue: value))
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
      let value
    else { throw unavailable }
    return value.takeRetainedValue() as String
  }
  return try AudioEndpoint(
    id: property(kAudioDevicePropertyDeviceUID), name: property(kAudioObjectPropertyName))
}

private func microphone(_ id: String) throws -> AudioEndpoint {
  switch AVCaptureDevice.authorizationStatus(for: .audio) {
  case .restricted, .denied: throw micPermission
  default: break
  }
  let device = id.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: id)
  guard let device, device.isConnected, device.hasMediaType(.audio) else {
    throw CaptureError("Select an available microphone in System Settings > Sound > Input.")
  }
  return AudioEndpoint(id: device.uniqueID, name: device.localizedName)
}

@MainActor final class MacRecorder {
  var onStatus: ((AudioStatus) -> Void)?
  var onExhausted: (() -> Void)?
  private var session: CaptureSession?
  private var starting: Progress?
  private var saved: AudioResult?

  init() {}

  static func microphones() -> [AudioEndpoint] {
    AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio,
      position: .unspecified
    ).devices.filter(\.isConnected).map {
      AudioEndpoint(id: $0.uniqueID, name: $0.localizedName)
    }
  }

  nonisolated static func selection(source: AudioSource, microphoneID: String) throws
    -> AudioSelection
  {
    try AudioSelection(
      source: source, microphone: source == .system ? nil : microphone(microphoneID),
      output: source == .mic ? nil : defaultOutput(),
      followsDefault: source == .system || microphoneID.isEmpty)
  }

  func start(_ selection: AudioSelection, directory: URL) async throws {
    guard starting == nil, session == nil else {
      throw CaptureError("A recording is already open.")
    }
    saved = nil
    let request = Progress(totalUnitCount: 1)
    starting = request
    defer { starting = nil }
    let capture = CaptureSession(selection: selection, directory: directory)
    capture.report = { [weak self, weak capture] status, exhausted in
      guard let self, let capture, self.session === capture else { return }
      self.onStatus?(status)
      if exhausted { self.onExhausted?() }
    }
    session = capture
    do {
      try await withTaskCancellationHandler {
        try Task.checkCancellation()
        try capture.validate()
        try await selection.authorizeMicrophone {
          if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
          return await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard !request.isCancelled else { throw CancellationError() }
        try await capture.perform { try capture.begin(request) }
      } onCancel: {
        request.cancel()
      }
    } catch {
      if session === capture { session = nil }
      throw error
    }
  }

  func pause() async throws {
    guard let session else { throw CaptureError("No recording is open.") }
    try await session.perform { session.pause() }
  }

  func resume() async throws {
    guard let session else { throw CaptureError("No recording is open.") }
    let request = Progress(totalUnitCount: 1)
    starting = request
    defer { starting = nil }
    try await withTaskCancellationHandler {
      try await session.perform { try session.begin(request) }
    } onCancel: {
      request.cancel()
    }
  }

  func stop() async throws -> AudioResult {
    if let saved { return saved }
    starting?.cancel()
    guard let session else { throw CaptureError("No recording is open.") }
    let result = try await session.perform { try session.save() }
    if self.session === session {
      saved = result
      self.session = nil
    }
    return result
  }

  func cancel() async {
    saved = nil
    starting?.cancel()
    guard let session else { return }
    self.session = nil
    await withCheckedContinuation { continuation in
      session.control.async {
        session.discard()
        continuation.resume()
      }
    }
  }

  static func recover(directory: URL) async throws -> AudioResult {
    try await Task.detached(priority: .userInitiated) {
      try RecordingJournal.publish(directory: directory)
    }.value
  }
}

// Device operations can block while macOS negotiates access. Never make an
// audio callback or the main thread wait on that queue.
private final class CaptureSession: @unchecked Sendable {
  let control = DispatchQueue(label: "local.vox.control", qos: .userInitiated)
  private let writer = DispatchQueue(label: "local.vox.writer", qos: .userInitiated)
  private let selection: AudioSelection
  private let directory: URL
  private var journal: RecordingJournal?
  private var mic: MicrophoneTrack?
  private var playback: PlaybackTrack?
  private var timer: DispatchSourceTimer?
  private var stopped = false
  var report: (@MainActor (AudioStatus, Bool) -> Void)?

  init(selection: AudioSelection, directory: URL) {
    self.selection = selection
    self.directory = directory
  }

  func perform<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      control.async { continuation.resume(with: Result { try body() }) }
    }
  }

  private var microphoneID: String {
    selection.followsDefault ? "" : selection.microphone?.id ?? ""
  }

  func validate() throws {
    try selection.validate(
      current: MacRecorder.selection(source: selection.source, microphoneID: microphoneID))
  }

  func begin(_ request: Progress) throws {
    guard !stopped, timer == nil, !request.isCancelled else { throw CancellationError() }
    if journal == nil {
      journal = try RecordingJournal(directory: directory, source: selection.source)
    }
    guard let journal else { throw CaptureError("Cannot open recording files.") }
    let (useMic, useSystem) = writer.sync { (journal.active(.mic), journal.active(.system)) }
    guard useMic || useSystem else {
      throw CaptureError("No inputs remain. Stop to save the recording.")
    }
    func checkDevices() throws {
      guard !request.isCancelled else { throw CancellationError() }
      if useMic, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
        throw micPermission
      }
      let current = try AudioSelection(
        source: selection.source,
        microphone: useMic ? microphone(microphoneID) : selection.microphone,
        output: useSystem ? defaultOutput() : selection.output,
        followsDefault: selection.followsDefault)
      try selection.validate(current: current)
    }
    do {
      try checkDevices()
      if useSystem, let endpoint = selection.output {
        let track = PlaybackTrack()
        playback = track
        try track.prepare(endpoint: endpoint, writer: writer, journal: journal)
        try checkDevices()
        try track.start()
        try checkDevices()
      }
      if useMic, let endpoint = selection.microphone {
        let track = try MicrophoneTrack(endpoint: endpoint, writer: writer, journal: journal)
        mic = track
        try checkDevices()
        try track.start()
        try checkDevices()
      }
    } catch {
      releaseDevices()
      throw error
    }
    writer.sync { journal.resume(at: captureTime) }
    let timer = DispatchSource.makeTimerSource(queue: control)
    timer.schedule(deadline: .now(), repeating: .milliseconds(200))
    timer.setEventHandler { [weak self] in self?.tick() }
    self.timer = timer
    timer.resume()
  }

  private func tick() {
    guard let journal, timer != nil else { return }
    let micLost =
      mic != nil
      && (mic?.connected != true || (try? microphone(microphoneID)) != selection.microphone)
    let outputLost = playback != nil && (try? defaultOutput()) != selection.output
    let (status, keepMic, keepSystem) = writer.sync {
      if micLost { journal.lose(.mic, reason: "Disconnected or input changed.") }
      if outputLost { journal.lose(.system, reason: "Disconnected or output changed.") }
      return (journal.status(at: captureTime), journal.active(.mic), journal.active(.system))
    }
    if !keepMic {
      mic?.stop()
      mic = nil
    }
    if !keepSystem {
      playback?.stop()
      playback = nil
    }
    let exhausted = !keepMic && !keepSystem
    if exhausted { pause() }
    DispatchQueue.main.async { [report] in report?(status, exhausted) }
  }

  private func releaseDevices() {
    timer?.cancel()
    timer = nil
    playback?.stop()
    playback = nil
    mic?.stop()
    mic = nil
  }

  func pause() {
    guard timer != nil, let journal else { return }
    let end = captureTime
    writer.async { journal.pause(at: end) }
    releaseDevices()
    let status = writer.sync { journal.status(at: end) }
    DispatchQueue.main.async { [report] in report?(status, false) }
  }

  func save() throws -> AudioResult {
    guard let journal else { throw CaptureError("No recording has started.") }
    stopped = true
    pause()
    try writer.sync { try journal.close(at: captureTime) }
    return try RecordingJournal.publish(directory: directory)
  }

  func discard() {
    stopped = true
    releaseDevices()
    writer.sync { journal = nil }
  }

  deinit { releaseDevices() }
}
