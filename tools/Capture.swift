import AVFoundation
import CoreAudio

private func fail(_ message: String) -> Never {
    fputs("\(message)\n", stderr)
    exit(1)
}

private func check() throws {
    let mic: String
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: mic = "authorized"
    case .restricted: mic = "restricted"
    case .notDetermined: mic = "notDetermined"
    default: mic = "denied"
    }
    let status: [String: Any] = [
        "mic": mic,
        "input": AVCaptureDevice.default(for: .audio) != nil,
        // Core Audio has no public, nonprompting authorization query for process taps.
        "system": NSNull(),
    ]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: status))
    print()
}

private var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

private let tapPermission = "Allow system audio only in System Settings > Privacy & Security > Screen & System Audio Recording, then retry."

// The audio device owns the input memory only until its callback returns. Copy into
// a bounded FIFO so neither disk writes nor a stalled writer block the audio thread.
private final class SystemTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?

    func prepare(queue: DispatchQueue, consume: @escaping (AVAudioPCMBuffer, Double) -> Void) {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Vox"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else {
            fail("Cannot tap system audio. \(tapPermission)")
        }

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        guard AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream) == noErr,
              let format = AVAudioFormat(streamDescription: &stream),
              format.commonFormat == .pcmFormatFloat32 else {
            fail("Cannot read system audio format. Check Sound > Output.")
        }

        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Vox",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &device) == noErr else {
            fail("Cannot create the system audio device. Check Sound > Output and retry.")
        }

        let buffers = (0..<64).map { _ -> AVAudioPCMBuffer in
            guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
                fail("Could not allocate a system audio buffer.")
            }
            return b
        }
        let available = DispatchSemaphore(value: buffers.count)
        var index = 0
        let io = DispatchQueue(label: "local.vox.tap", qos: .userInteractive)
        let result = AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { _, input, time, _, _ in
            let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = source.first, first.mDataByteSize > 0 else { return }
            guard available.wait(timeout: .now()) == .success else {
                fail("System audio writer fell behind. Check disk space and retry.")
            }
            let buffer = buffers[index]
            index = (index + 1) % buffers.count
            let count = first.mDataByteSize / stream.mBytesPerFrame
            guard count <= buffer.frameCapacity, source.count == buffer.audioBufferList.pointee.mNumberBuffers else {
                fail("System output format changed. Restart the recording.")
            }
            buffer.frameLength = count
            let destination = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            for i in source.indices {
                guard let data = source[i].mData, source[i].mDataByteSize == destination[i].mDataByteSize else {
                    fail("Cannot read system audio. Check Sound > Output.")
                }
                memcpy(destination[i].mData!, data, Int(source[i].mDataByteSize))
            }
            let timestamp = CMClockMakeHostTimeFromSystemUnits(time.pointee.mHostTime).seconds
            queue.async {
                consume(buffer, timestamp)
                available.signal()
            }
        }
        guard result == noErr else { fail("Cannot attach the system audio input. Check Sound > Output.") }
    }

    func start() {
        guard let proc, AudioDeviceStart(device, proc) == noErr else {
            fail("Cannot start system audio. \(tapPermission)")
        }
    }

    func stop() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }
}

// All track mutations run on one serial queue.
private final class Track {
    let name: String
    private(set) var start: Double?
    private(set) var lastData: Double?
    private(set) var audible = false
    private var file: AVAudioFile?
    private var buffer: AVAudioPCMBuffer?
    private var sourceFormat: CMFormatDescription?
    private var frames: Int64 = 0

    init(_ name: String) { self.name = name }

    private func open(_ format: AVAudioFormat) throws {
        let url = URL(fileURLWithPath: "\(name).caf")
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                               commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    // Both clocks can drift. Ignore small jitter, fill gaps and skip overlapping samples.
    private func align(to timestamp: Double) throws -> Int64 {
        guard let start, let file else { return 0 }
        let format = file.processingFormat
        let remaining = Int64(((timestamp - start) * format.sampleRate).rounded()) - frames
        guard abs(remaining) > Int64(format.sampleRate * 0.005) else { return 0 }
        if remaining < 0 { return -remaining }
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            fail("Could not allocate a silence buffer for \(name).")
        }
        silence.frameLength = silence.frameCapacity
        for plane in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            memset(plane.mData!, 0, Int(plane.mDataByteSize))
        }
        var left = remaining
        while left > 0 {
            let count = min(left, Int64(silence.frameCapacity))
            silence.frameLength = AVAudioFrameCount(count)
            try file.write(from: silence)
            frames += count
            left -= count
        }
        return 0
    }

    func append(_ sample: CMSampleBuffer, at timestamp: Double) {
        guard sample.isValid, sample.dataReadiness == .ready, sample.numSamples > 0,
              let description = sample.formatDescription else { return }
        let count = AVAudioFrameCount(sample.numSamples)
        if sourceFormat == nil { sourceFormat = description }
        guard sourceFormat == description else {
            fail("The microphone format changed. Restart the recording.")
        }
        if (buffer?.frameCapacity ?? 0) < count {
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)
        }
        guard let buffer else { fail("Could not allocate a microphone buffer.") }
        buffer.frameLength = count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(count), into: buffer.mutableAudioBufferList
        ) == noErr else { fail("Could not read microphone audio. Check Sound > Input.") }
        append(buffer, at: timestamp)
    }

    func append(_ pcm: AVAudioPCMBuffer, at timestamp: Double) {
        let arrival = now
        guard timestamp.isFinite, timestamp <= arrival + 2, timestamp >= arrival - 60 else {
            fail("Invalid \(name) audio clock. Restart the recording.")
        }
        do {
            if file == nil {
                try open(pcm.format)
                start = timestamp
            }
            lastData = arrival
            let skip = try align(to: timestamp)
            guard skip < pcm.frameLength else { return }
            if skip > 0 {
                let bytes = Int(skip) * Int(pcm.format.streamDescription.pointee.mBytesPerFrame)
                for plane in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
                    let data = plane.mData!
                    memmove(data, data + bytes, Int(plane.mDataByteSize) - bytes)
                }
                pcm.frameLength -= AVAudioFrameCount(skip)
            }
            if name == "system" && !audible {
                for plane in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
                    let data = plane.mData!.assumingMemoryBound(to: Float.self)
                    let samples = UnsafeBufferPointer(start: data, count: Int(plane.mDataByteSize) / 4)
                    if samples.contains(where: { $0 != 0 }) { audible = true; break }
                }
            }
            try file?.write(from: pcm)
            frames += Int64(pcm.frameLength)
        } catch {
            fail("Could not write \(name) audio. Check available disk space and folder permissions.")
        }
    }

    func finish(at end: Double) throws {
        _ = try align(to: end)
        file?.close()
    }
}

private final class Recorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "local.vox.capture")
    private let mic: Track?
    private let system: Track?
    private var session: AVCaptureSession?
    private var tap: SystemTap?
    private var ready = false
    private var end: Double?
    private var watchdog: DispatchSourceTimer?
    private let micPermission = "Allow microphone access in System Settings > Privacy & Security > Microphone, then retry."

    init(_ mode: String) {
        mic = mode == "system" ? nil : Track("mic")
        system = mode == "mic" ? nil : Track("system")
    }

    func start() {
        if mic != nil {
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                guard allowed else { fail(self.micPermission) }
                self.queue.async { self.startSystem() }
            }
        } else {
            startSystem()
        }
    }

    private func startSystem() {
        if let system {
            let tap = SystemTap()
            self.tap = tap
            tap.prepare(queue: queue) { buffer, timestamp in
                system.append(buffer, at: timestamp)
                self.announceIfReady()
            }
        }
        if mic != nil { startMic() }
        tap?.start()
        let started = now
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 1)
        timer.setEventHandler {
            if let mic = self.mic, now - (mic.lastData ?? started) >= 5 {
                fail("No microphone data. Check Sound > Input and retry.")
            }
            if let system = self.system, now - (system.lastData ?? started) >= 5 {
                fail("No system audio data. Check Sound > Output. \(tapPermission)")
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func startMic() {
        guard let device = AVCaptureDevice.default(for: .audio), device.isConnected else {
            fail("Select an available microphone in System Settings > Sound > Input.")
        }
        let session = AVCaptureSession()
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            fail("Cannot open the default microphone. Check Sound > Input and microphone access.")
        }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true,
                                AVLinearPCMIsBigEndianKey: false]
        guard session.canAddOutput(output) else { fail("Cannot attach the microphone audio output.") }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        self.session = session
        for (event, object) in [(AVCaptureSession.runtimeErrorNotification, session as NSObject),
                                (AVCaptureSession.didStopRunningNotification, session),
                                (AVCaptureDevice.wasDisconnectedNotification, device)] {
            NotificationCenter.default.addObserver(forName: event, object: object, queue: nil) { _ in
                self.queue.async {
                    if self.end == nil { fail("Microphone interrupted. Check Sound > Input and retry.") }
                }
            }
        }
        session.startRunning()
        guard session.isRunning else { fail("Could not start the microphone. Check Sound > Input.") }
    }

    private func announceIfReady() {
        guard !ready, mic == nil || mic?.start != nil, system == nil || system?.start != nil else { return }
        ready = true
        print("READY")
        fflush(stdout)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard end == nil, let mic, let clock = session?.synchronizationClock else { return }
        let time = CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock())
        mic.append(sample, at: time.seconds)
        announceIfReady()
    }

    func stop() {
        guard end == nil else { return }
        guard ready else { fail("Recording cancelled before startup completed.") }
        end = now
        watchdog?.cancel()
        tap?.stop()
        session?.stopRunning()
        // Drain any buffers enqueued by the final device callback before closing files.
        queue.async { self.finish() }
    }

    private func finish() {
        guard let end else { return }
        let silent = system?.audible == false
        if silent && mic == nil {
            fail("System audio was silent. Play audio while recording. \(tapPermission)")
        }
        do {
            try mic?.finish(at: end)
            try system?.finish(at: end)
            if let m = mic?.start, let s = system?.start {
                let first = min(m, s)
                var offsets: [String: Any] = ["mic": m - first, "system": s - first]
                if silent { offsets["systemSilent"] = true }
                try JSONSerialization.data(withJSONObject: offsets).write(to: URL(fileURLWithPath: "offsets.json"))
            }
        } catch { fail("Could not finish recording. Check available disk space and folder permissions.") }
        exit(0)
    }
}

guard CommandLine.arguments.count == 2 else { fail("Usage: vox-capture mic|system|both|--check") }
let mode = CommandLine.arguments[1]
if mode == "--check" {
    do { try check() } catch { fail("Could not report capture status.") }
    exit(0)
}
guard ["mic", "system", "both"].contains(mode) else { fail("Unknown capture source.") }
private let recorder = Recorder(mode)
private let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: recorder.queue)
    source.setEventHandler { recorder.stop() }
    source.resume()
    return source
}
DispatchQueue.global().async {
    while true {
        let byte = getchar()
        if byte == EOF || byte == 10 { break }
    }
    recorder.queue.async { recorder.stop() }
}
recorder.queue.async { recorder.start() }
dispatchMain()
