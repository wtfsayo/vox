import CoreAudio

struct MeetingDetection {
  // Browsers and conferencing apps can put input and output in separate helpers.
  private static let clients = [
    "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.apple.facetime",
    "com.apple.avconferenced", "com.cisco.webexmeetingsapp", "cisco.webexteams",
    "com.tinyspeck.slackmacgap", "com.hnc.discord", "com.skype.skype",
    "com.apple.safari", "com.apple.webkit", "com.google.chrome", "org.mozilla.firefox",
    "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.browser",
  ]

  private var inputs = Set<String>()
  private var outputs = Set<String>()

  mutating func observe(bundleID: String, input: Bool, output: Bool) {
    let id = bundleID.lowercased()
    guard let client = Self.clients.first(where: { id == $0 || id.hasPrefix($0 + ".") }) else {
      return
    }
    if input { inputs.insert(client) }
    if output { outputs.insert(client) }
  }

  var likelyCall: Bool { !inputs.isDisjoint(with: outputs) }

  static func current() -> Bool {
    guard let processes = try? AudioHardwareSystem.shared.processes else { return false }
    var detection = MeetingDetection()
    for process in processes {
      let input = (try? process.isRunningInput) == true
      let output = (try? process.isRunningOutput) == true
      guard input || output, let id = try? process.bundleID else { continue }
      detection.observe(bundleID: id, input: input, output: output)
      if detection.likelyCall { return true }
    }
    return false
  }
}
