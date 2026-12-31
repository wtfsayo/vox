import AVFoundation
import Darwin
import Foundation

struct VoxLanguage: Identifiable, Codable, Hashable, Sendable {
  let code: String
  let name: String
  var id: String { code }
}

enum VoxMode: String, CaseIterable, Codable, Sendable {
  case automatic, fast, quality
}

struct VoxPlan: Codable, Equatable, Sendable {
  let language: String
  let engine: String
  let downloadBytes: Int64
  let cached: Bool
  let note: String?
  let replay: [String]
}

enum VoxCLI {
  private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private struct Diagnostic: Decodable {
    let reason: String
    let message: String
  }

  private struct Catalog: Decodable { let languages: [VoxLanguage] }
  private struct Response: Decodable {
    struct Model: Decodable {
      let downloadBytes: Int64
      let cached: Bool
    }
    struct Selection: Decodable { let replay: [String] }
    let language: String
    let engine: String
    let model: Model
    let note: String?
    let selection: Selection
    let transcript: String?

    var plan: VoxPlan {
      VoxPlan(
        language: language, engine: engine, downloadBytes: model.downloadBytes,
        cached: model.cached, note: note, replay: selection.replay)
    }
  }

  private static let paths: [String] = {
    #if arch(arm64)
      let prefixes = ["/opt/homebrew", "/usr/local"]
    #else
      let prefixes = ["/usr/local", "/opt/homebrew"]
    #endif
    let inherited = ProcessInfo.processInfo.environment["PATH", default: ""]
      .split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
    return inherited
      + prefixes.flatMap {
        [
          "\($0)/bin", "\($0)/opt/vox/bin", "\($0)/opt/vox/libexec/bin",
          "\($0)/opt/ffmpeg/bin", "\($0)/opt/ffmpeg-full/bin",
        ]
      } + ["/usr/bin", "/bin"]
  }()

  static func executable(named name: String) throws -> URL {
    let files = FileManager.default
    for path in paths {
      let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name)
      var directory: ObjCBool = false
      if files.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue,
        files.isExecutableFile(atPath: url.path)
      {
        return url
      }
    }
    let formula = name == "vox" ? "wtfsayo/tap/vox" : "ffmpeg"
    throw Failure(
      message: "Can’t find \(name). Run brew install \(formula) in Terminal, then try again.")
  }

  static func languages() async throws -> [VoxLanguage] {
    let catalog: Catalog = try await run(["languages"])
    return catalog.languages
  }

  static func plan(language: String, mode: VoxMode, offline: Bool) async throws -> VoxPlan {
    var arguments = ["fetch", "-l", language, "--dry-run"]
    if mode != .automatic { arguments += ["--mode", mode.rawValue] }
    if offline { arguments.append("--offline") }
    let response: Response = try await run(arguments)
    let plan = response.plan
    try validate(plan)
    return plan
  }

  private static func validate(_ plan: VoxPlan) throws {
    func validToken(_ token: String) -> Bool {
      token.first?.isLetter == true && token.utf8.count <= 64
        && token.allSatisfy {
          $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0))
        }
    }
    guard validToken(plan.language), validToken(plan.engine),
      plan.replay == ["-l", plan.language, "-m", plan.engine]
    else {
      throw Failure(
        message: "The saved model choice is invalid. Choose a language and model again.")
    }
  }

  static func download(_ plan: VoxPlan) async throws {
    try validate(plan)
    let response: Response = try await run(["fetch"] + plan.replay)
    guard response.model.cached, response.selection.replay == plan.replay else {
      throw Failure(message: "The selected model isn’t ready. Check the download and try again.")
    }
  }

  // A decoder can invent words for digital silence. Stop scanning as soon as a sample is nonzero.
  private static func isSilentWAV(_ url: URL) throws -> Bool {
    guard url.pathExtension.lowercased() == "wav",
      let audio = try? AVAudioFile(forReading: url), audio.length > 0,
      let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192),
      let channels = buffer.floatChannelData
    else { return false }
    while audio.framePosition < audio.length {
      try Task.checkCancellation()
      try audio.read(into: buffer)
      guard buffer.frameLength > 0 else { break }
      for channel in 0..<Int(buffer.format.channelCount) {
        if UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)).contains(
          where: { $0 != 0 })
        {
          return false
        }
      }
    }
    return true
  }

  static func transcribe(_ url: URL, plan: VoxPlan) async throws -> String {
    try validate(plan)
    guard url.isFileURL else { throw Failure(message: "Choose a local audio or video file.") }
    if try isSilentWAV(url) {
      throw Failure(
        message: "No speech found. The audio was silent. Check the input and try again.")
    }
    let response: Response = try await run(["transcribe", url.path, "--offline"] + plan.replay)
    guard response.selection.replay == plan.replay else {
      throw Failure(message: "Vox returned a different model. Check your language and try again.")
    }
    guard let text = response.transcript,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw Failure(message: "No speech found. Check the audio and language, then retry.")
    }
    return text
  }

  private static func run<T: Decodable>(_ arguments: [String]) async throws -> T {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = try executable(named: "vox")
    process.arguments = arguments + ["--json"]
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = paths.joined(separator: ":")
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors

    let (stdout, stderr) = try await withTaskCancellationHandler {
      try Task.checkCancellation()
      try process.run()
      // Cancellation can arrive between the preflight check and spawn.
      if Task.isCancelled { stop(process) }
      async let out = drain(output)
      async let err = drain(errors)
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .utility).async {
          process.waitUntilExit()
          done.resume()
        }
      }
      return try await (out, err)
    } onCancel: {
      stop(process)
    }
    try Task.checkCancellation()
    let decoder = JSONDecoder()
    guard process.terminationStatus == 0 else {
      if let diagnostic = try? decoder.decode(Diagnostic.self, from: stderr) {
        if diagnostic.reason == "missing_model" {
          throw Failure(
            message: "This model isn’t on your Mac. Download it in Settings, then retry.")
        }
        if diagnostic.message.hasPrefix("No speech recognized") {
          throw Failure(message: "No speech found. Check the audio and language, then retry.")
        }
        throw Failure(message: diagnostic.message)
      }
      throw Failure(
        message:
          "Vox stopped before finishing. Run vox doctor in Terminal to check the installation.")
    }
    do {
      return try decoder.decode(T.self, from: stdout)
    } catch is DecodingError {
      throw Failure(
        message: "Can’t read the Vox response. Update the Vox command-line tool and try again.")
    }
  }

  private static func drain(_ pipe: Pipe) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(with: Result { try pipe.fileHandleForReading.readToEnd() ?? Data() })
      }
    }
  }

  private static func stop(_ process: Process) {
    guard process.isRunning else { return }
    process.terminate()
    // Native inference can defer Python’s SIGTERM handler until the model returns.
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
  }
}
