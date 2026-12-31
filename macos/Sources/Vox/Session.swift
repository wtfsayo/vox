import Foundation

// A fresh recorder owns each take. The interface also lets tests suspend a
// permission request without ever opening a device.
@MainActor
protocol SessionRecorder: AnyObject {
  init()
  static func microphones() -> [AudioEndpoint]
  static func selection(source: AudioSource, microphoneID: String) throws -> AudioSelection
  var onStatus: ((AudioStatus) -> Void)? { get set }
  var onExhausted: (() -> Void)? { get set }
  func start(_ selection: AudioSelection, directory: URL) async throws
  func pause() async throws
  func resume() async throws
  func stop() async throws -> AudioResult
  func cancel() async
}

extension MacRecorder: SessionRecorder {}

// Save intent before asking for permission. Audio recovery must not use the
// current language or retention preferences for a previous recording.
struct Session: Codable, Sendable {
  let kind: EntryKind
  let plan: VoxPlan
  let temporary: Bool
  let keepAudio: Bool

  init(meeting: Bool, plan: VoxPlan, saveDictations: Bool, keepDictationAudio: Bool) {
    kind = meeting ? .meeting : .dictation
    self.plan = plan
    temporary = !meeting && !saveDictations
    keepAudio = meeting || temporary || keepDictationAudio
  }

  func prepare(_ directory: URL) throws {
    let files = FileManager.default
    try files.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(self).write(
      to: directory.appendingPathComponent("session.json"),
      options: .atomic)
  }

  static func read(_ directory: URL) throws -> Session {
    let data = try Data(contentsOf: directory.appendingPathComponent("session.json"))
    return try JSONDecoder().decode(Self.self, from: data)
  }

  // Publishing a WAV is not completion: Vox can crash before transcription.
  private static let completion = ".transcribed"

  static func markTranscribed(in directory: URL) throws {
    guard !transcribed(in: directory) else { return }
    try Data().write(to: directory.appendingPathComponent(completion), options: .withoutOverwriting)
  }

  static func transcribed(in directory: URL) -> Bool {
    let marker = directory.appendingPathComponent(completion)
    return (try? marker.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
  }

  static let files = [
    "recording.wav", "mic.s16le", "system.s16le", "mix.partial", "capture.json", "session.json",
    completion,
  ]

  static func interrupted(in folder: URL, excluding ids: Set<UUID>) throws -> [URL] {
    let files = FileManager.default
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
    let contents: [URL]
    do {
      guard try folder.resourceValues(forKeys: keys).isSymbolicLink != true else {
        throw CocoaError(.fileReadInvalidFileName)
      }
      contents = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
    } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
      return []
    }
    return try contents.compactMap { directory -> URL? in
      guard let id = UUID(uuidString: directory.lastPathComponent),
        id.uuidString == directory.lastPathComponent, !ids.contains(id)
      else { return nil }
      let properties = try directory.resourceValues(forKeys: keys)
      guard properties.isDirectory == true, properties.isSymbolicLink != true,
        try files.contentsOfDirectory(atPath: directory.path).contains(where: Self.files.contains)
      else { return nil }
      // Enumeration can expand /var to /private/var. Keep the library's path for ownership checks.
      return folder.appendingPathComponent(id.uuidString, isDirectory: true)
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
}
