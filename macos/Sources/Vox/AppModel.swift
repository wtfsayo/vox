import AppKit
import Combine
import Foundation

enum Page: Hashable { case dictation, meeting, library }
enum LibraryFilter: CaseIterable { case dictations, meetings, files, attention, all }
enum CapturePhase: Equatable { case idle, starting, recording, paused, stopping }

@MainActor
final class AppModel: ObservableObject {
  let library: Library
  @Published private(set) var page: Page = .dictation
  @Published var selectedID: UUID? {
    didSet { if selectedID != nil { reviewingBatch = false } }
  }
  @Published private(set) var reviewingBatch = false
  @Published private(set) var showingNewRecording = false
  @Published var newRecordingPrompt: UUID?
  @Published var libraryQuery = "" {
    didSet {
      if libraryQuery != oldValue { clearNonmatchingSelection() }
    }
  }
  @Published var sidebarHidden = false
  let focusLibrarySearch = PassthroughSubject<Void, Never>()
  @Published var libraryFilter = LibraryFilter.all
  @Published var reviewRequest: UUID?
  private var recorderPage: Page = .dictation
  @Published var language: String {
    didSet {
      guard language != oldValue else { return }
      defaults.set(language, forKey: "language")
      updateRecents()
      requestPlan()
    }
  }
  @Published var mode: VoxMode {
    didSet {
      guard mode != oldValue else { return }
      defaults.set(mode.rawValue, forKey: "mode")
      requestPlan()
    }
  }
  @Published var microphoneID: String {
    didSet {
      defaults.set(microphoneID, forKey: "microphoneID")
      refreshDevices()
    }
  }
  @Published var source: AudioSource = .mic {
    didSet { refreshDevices() }
  }
  @Published var menuBarMode: Bool {
    didSet { defaults.set(menuBarMode, forKey: "menuBarMode") }
  }
  @Published var saveDictations: Bool {
    didSet { defaults.set(saveDictations, forKey: "saveDictations") }
  }
  @Published var keepDictationAudio: Bool {
    didSet { defaults.set(keepDictationAudio, forKey: "keepDictationAudio") }
  }
  @Published private(set) var languages: [VoxLanguage] = []
  @Published private(set) var recentLanguages: [VoxLanguage] = []
  @Published private(set) var microphones: [AudioEndpoint] = []
  @Published private(set) var selection: AudioSelection?
  @Published private(set) var plan: VoxPlan?
  @Published private(set) var alternative: VoxPlan?
  @Published private(set) var busy: String?
  @Published var problem: String?
  @Published private(set) var setupProblem: String?
  @Published private(set) var catalogProblem: String?
  @Published private(set) var deviceProblem: String?
  @Published var settingsPane: SettingsView.Pane = .general
  @Published private(set) var phase: CapturePhase = .idle
  @Published private(set) var isMeeting = false
  @Published private(set) var audio = AudioStatus()
  @Published private(set) var recoveries: [URL] = []

  var presentWindow: (() -> Void)?
  var presentSettings: (() -> Void)?
  var presentRecorder: (() -> Bool)?
  var hideRecorder: (() -> Void)?
  var onStopped: ((Bool) -> Void)?

  private let root: URL
  private let defaults: UserDefaults
  private let recorderType: SessionRecorder.Type
  private let resolve: (String, VoxMode, Bool) async throws -> VoxPlan
  private var changes = Set<AnyCancellable>()
  private var work: Task<Void, Never>?
  private var catalog: Task<Void, Never>?
  @Published private(set) var pendingFiles: [URL] = []
  @Published private var lastID: UUID?
  enum Delivery { case copied, exported }
  @Published private(set) var delivery: Delivery?
  private var previousDelivery: Delivery?
  @Published private var previousID: UUID?
  private var stripJob: UUID?
  private let writeClipboard: @MainActor (String) -> Bool
  private var micSelection: AudioSelection?
  private var confirming = false
  private var presentingStrip = false
  private var recovering: URL?
  private var closed = false

  private struct Take {
    let id: UUID
    let directory: URL
    let session: Session
    let recorder: SessionRecorder
    let source: AudioSource
  }
  private var take: Take?
  private var transition: Task<Void, Never>?
  private var discarding = false

  var meetingFolder: URL { root.appendingPathComponent("Meetings", isDirectory: true) }
  private var temporaryFolder: URL { root.appendingPathComponent("Temporary", isDirectory: true) }
  var canCancelWork: Bool { work != nil && busy != nil }
  var canRetryTranscription: Bool { phase == .idle && busy == nil }
  var isRecovering: Bool { recovering != nil }
  var temporaryWorkWarning: String? {
    let interrupted = recoveries.contains {
      $0.deletingLastPathComponent().standardizedFileURL == temporaryFolder.standardizedFileURL
    }
    let count = library.entries.count(where: \.temporary)
    if count == 0 {
      return interrupted
        ? "Quitting deletes interrupted dictation audio. Recover it first to keep it." : nil
    }
    let subject = count == 1 ? "your temporary dictation" : "your temporary dictations"
    if interrupted {
      return
        "Quitting deletes \(subject) and interrupted dictation audio. Recover the audio and copy or export any text you need."
    }
    if delivery != nil {
      return "Quitting deletes \(subject) from Vox. Your copies and exports aren’t affected."
    }
    return "Quitting deletes \(subject) from Vox. Copy or export any text you need first."
  }
  var hasTemporaryWork: Bool { temporaryWorkWarning != nil }
  var captureID: UUID? { take?.id }
  var capturedSource: AudioSource { take?.source ?? .mic }
  var dictationInput: AudioEndpoint? { micSelection?.microphone }
  var previousDictation: LibraryEntry? {
    guard let previousID else { return nil }
    return library.entries.first { $0.id == previousID }
  }
  var canStartDictation: Bool {
    guard let last = lastDictation else { return true }
    return Safety.canReplace(
      temporary: last.temporary, delivered: delivery != nil,
      pending: last.state == .queued || last.state == .processing)
  }
  var lastDictation: LibraryEntry? {
    guard let lastID else { return nil }
    return library.entries.first { $0.id == lastID && $0.kind == .dictation }
  }
  var canReviewLast: Bool {
    Safety.canReviewLast(available: lastDictation != nil, idle: phase == .idle)
  }
  var canCopyLast: Bool {
    guard let entry = lastDictation else { return false }
    return Safety.canCopy(
      ready: entry.state != .queued && entry.state != .processing,
      hasText: !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      capturing: phase != .idle)
  }

  convenience init() {
    self.init(root: Workspace.defaultRoot, defaults: .standard)
  }

  init(
    root: URL, defaults: UserDefaults, recorderType: SessionRecorder.Type = MacRecorder.self,
    library: Library? = nil,
    writeClipboard: @escaping @MainActor (String) -> Bool = { LocalClipboard.write($0) },
    resolve: @escaping (String, VoxMode, Bool) async throws -> VoxPlan = VoxCLI.plan
  ) {
    self.root = root
    self.defaults = defaults
    self.recorderType = recorderType
    self.resolve = resolve
    language = defaults.string(forKey: "language") ?? "en"
    mode = defaults.string(forKey: "mode").flatMap(VoxMode.init(rawValue:)) ?? .automatic
    microphoneID = defaults.string(forKey: "microphoneID") ?? ""
    menuBarMode = defaults.bool(forKey: "menuBarMode")
    saveDictations = defaults.bool(forKey: "saveDictations")
    keepDictationAudio = defaults.bool(forKey: "keepDictationAudio")
    lastID = defaults.string(forKey: "lastDictation").flatMap(UUID.init(uuidString:))
    self.writeClipboard = writeClipboard
    self.library = library ?? Library(root: root, defaults: defaults)
    self.library.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(
      in: &changes)
    self.library.onEdit = { [weak self] id in
      guard let self else { return }
      if lastID == id { delivery = nil }
      if previousID == id { previousDelivery = nil }
    }
    self.library.onCompletion = { [weak self] id in self?.completed(id) }
    self.library.onRemoval = { [weak self] id in
      guard let self else { return }
      if selectedID == id { selectedID = nil }
      if lastID == id {
        hideResult()
        setLast(nil)
      }
    }
  }

  func load() {
    library.resumeSync()
    refresh()
    if !recoveries.isEmpty { showAttention() }
  }

  func refresh() {
    guard !closed else { return }
    problem = nil
    refreshDevices()
    scanRecoveries()
    loadLanguages()
    if work == nil { requestPlan() }
  }

  func loadLanguages() {
    guard !closed, languages.isEmpty, catalog == nil else { return }
    catalogProblem = nil
    catalog = Task {
      defer { catalog = nil }
      do {
        let choices = try await VoxCLI.languages()
        guard !Task.isCancelled else { return }
        languages =
          [VoxLanguage(code: "auto", name: "Automatic detection")]
          + choices.filter { $0.code != "auto" }
        updateRecents()
      } catch {
        if !Task.isCancelled { catalogProblem = error.localizedDescription }
      }
    }
  }

  private func updateRecents() {
    let previous = defaults.stringArray(forKey: "recentLanguages") ?? []
    let codes = Array(([language] + previous.filter { $0 != language }).prefix(5))
    defaults.set(codes, forKey: "recentLanguages")
    recentLanguages = codes.compactMap { code in languages.first { $0.code == code } }
  }

  private func requestPlan(download: VoxPlan? = nil) {
    work?.cancel()
    setupProblem = nil
    plan = download
    if download == nil { alternative = nil }
    guard !closed, recovering == nil else { return }
    busy = download == nil ? "Checking models…" : "Downloading model…"
    work = Task { [language, mode] in
      do {
        try Task.checkCancellation()
        if let download {
          try await VoxCLI.download(download)
          try Task.checkCancellation()
        }
        let preferred = try await resolve(language, mode, false)
        try Task.checkCancellation()
        var offline: VoxPlan?
        if !preferred.cached { offline = try? await resolve(language, mode, true) }
        try Task.checkCancellation()
        work = nil
        busy = nil
        alternative = offline?.cached == true ? offline : nil
        plan = preferred
        if download != nil && !preferred.cached {
          setupProblem = "The selected model isn’t available yet. Check the download and try again."
        }
      } catch {
        guard !Task.isCancelled else { return }
        work = nil
        busy = nil
        plan = download
        setupProblem = error.localizedDescription
      }
    }
  }

  func cancelWork() {
    guard canCancelWork else { return }
    work?.cancel()
    work = nil
    busy = nil
    setupProblem = plan == nil ? "Model check cancelled." : "Download cancelled."
  }

  func retryModelCheck() {
    guard phase == .idle, busy == nil else { return }
    requestPlan()
  }

  func download() {
    guard let choice = plan, !choice.cached, busy == nil, phase == .idle else { return }
    let size = ByteCountFormatter.string(fromByteCount: choice.downloadBytes, countStyle: .file)
    guard
      confirm(
        "Download \(choice.engine)?", "Vox will download \(size) to this Mac.", action: "Download"),
      plan == choice, busy == nil, !closed
    else { return }
    requestPlan(download: choice)
  }

  func useAlternative() {
    guard let alternative, alternative.cached, busy == nil else { return }
    plan = alternative
    self.alternative = nil
    setupProblem = nil
  }

  func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.prompt = "Add to batch"
    panel.begin { [weak self] response in
      if response == .OK { self?.addFiles(panel.urls) }
    }
  }

  func addFiles(_ urls: [URL]) {
    guard !closed, !urls.isEmpty else { return }
    let local = urls.filter(\.isFileURL)
    if local.count != urls.count { problem = "Choose files stored on this Mac." }
    guard !local.isEmpty else {
      presentWindow?()
      return
    }
    var seen = Set(pendingFiles)
    for url in local where seen.insert(url).inserted { pendingFiles.append(url) }
    reviewFiles()
    if plan == nil && busy == nil { requestPlan() }
  }

  func reviewFiles() {
    guard !pendingFiles.isEmpty else { return }
    selectedID = nil
    reviewingBatch = true
    show(.library)
  }

  func browseLibrary() {
    reviewingBatch = false
    selectedID = nil
  }

  func removePendingFile(_ url: URL) {
    pendingFiles.removeAll { $0 == url }
    if pendingFiles.isEmpty { reviewingBatch = false }
  }

  func clearPendingFiles() {
    reviewingBatch = false
    pendingFiles.removeAll()
  }

  func transcribePendingFiles() {
    guard !closed, !pendingFiles.isEmpty, busy == nil, let plan, plan.cached else { return }
    var first: UUID?
    for url in pendingFiles {
      let id = UUID()
      if first == nil { first = id }
      library.enqueue(
        id: id, url: url, kind: .file, plan: plan, warnings: [], temporary: false, keepAudio: true)
    }
    if let first { openLibrary(first) }
    pendingFiles.removeAll()
  }

  private func clearNonmatchingSelection() {
    guard !libraryQuery.isEmpty, let selectedID else { return }
    if !library.entries.contains(where: { $0.id == selectedID && $0.matches(libraryQuery) }) {
      self.selectedID = nil
    }
  }

  func show(_ page: Page) {
    if page == .library {
      sidebarHidden = false
    } else {
      clearNonmatchingSelection()
      recorderPage = page
    }
    self.page = page
    presentWindow?()
  }

  func presentStorage() {
    settingsPane = .storage
    presentSettings?()
  }

  func showRecorder() {
    let target = phase == .idle ? recorderPage : (isMeeting ? .meeting : .dictation)
    if target == .meeting && phase == .idle { prepareMeeting() } else { show(target) }
  }

  func showLibraryOverview() {
    browseLibrary()
    show(.library)
  }

  func showAttention() {
    libraryFilter = .attention
    libraryQuery = ""
    showLibraryOverview()
  }

  func openLibrary(_ id: UUID) {
    libraryFilter = .all
    libraryQuery = ""
    selectedID = id
    show(.library)
  }

  func newRecording() {
    guard !closed, phase == .idle else { return }
    browseLibrary()
    if !canStartDictation, let last = lastDictation {
      showLast()
      if last.hasTranscript && last.state != .queued && last.state != .processing {
        newRecordingPrompt = last.id
      }
      return
    }
    reviewRequest = nil
    newRecordingPrompt = nil
    showingNewRecording = true
    show(.dictation)
  }

  func showLast() {
    guard canReviewLast else { return }
    showingNewRecording = false
    hideResult()
    show(.dictation)
    reviewRequest = lastID
  }

  func reviewDictation(_ id: UUID) {
    if id == lastID {
      showLast()
    } else if library.entries.contains(where: { $0.id == id && !$0.temporary }) {
      openLibrary(id)
    }
  }

  @discardableResult
  func copyLast() -> Bool {
    guard canCopyLast, let lastID else { return false }
    return copyEntry(lastID)
  }

  @discardableResult
  func copyEntry(_ id: UUID) -> Bool {
    guard phase == .idle, let entry = library.entries.first(where: { $0.id == id }),
      entry.state != .queued, entry.state != .processing,
      !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    guard writeClipboard(entry.text) else {
      problem = "Copy failed. Select the text and copy it again."
      if id == lastID { showLast() } else { openLibrary(id) }
      return false
    }
    if lastID == id, lastDictation?.text == entry.text { delivered(id, via: .copied) }
    return true
  }

  func didExport(_ id: UUID) { delivered(id, via: .exported) }

  private func delivered(_ id: UUID, via method: Delivery) {
    guard lastID == id else { return }
    delivery = method
    hideResult()
  }

  func hideResult() {
    stripJob = nil
    if phase == .idle { hideRecorder?() }
  }

  func dismissLast() {
    guard let entry = lastDictation, phase == .idle else { return }
    let detail =
      entry.temporary
      ? "This deletes the temporary recording and its text."
      : "The saved dictation stays in your library."
    guard
      confirm("Dismiss this dictation?", detail, action: "Dismiss", destructive: entry.temporary),
      lastID == entry.id, phase == .idle
    else { return }
    hideResult()
    setLast(previousID)
    delivery = previousDelivery
    previousDelivery = nil
    previousID = nil
    if entry.temporary { library.delete(entry.id) }
  }

  private func setLast(_ id: UUID?) {
    lastID = id
    delivery = nil
    defaults.set(id?.uuidString, forKey: "lastDictation")
  }

  private func completed(_ id: UUID) {
    guard lastID == id, let entry = lastDictation else { return }
    if entry.state == .ready, let prior = previousID {
      previousID = nil
      previousDelivery = nil
      library.delete(prior)
    }
    guard
      Safety.canPresentResult(
        current: stripJob == id, idle: phase == .idle, closed: closed)
    else { return }
    _ = presentRecorder?()
  }

  private func confirm(
    _ title: String, _ detail: String, action: String, destructive: Bool = false,
    cancel: String = "Cancel"
  )
    -> Bool
  {
    guard !confirming, !closed else { return false }
    confirming = true
    defer { confirming = false }
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: cancel)
    alert.addButton(withTitle: action).hasDestructiveAction = destructive
    return alert.runModal() == .alertSecondButtonReturn
  }

  func refreshDevices() {
    deviceProblem = nil
    microphones = recorderType.microphones()
    if source != .mic {
      micSelection = try? recorderType.selection(source: .mic, microphoneID: microphoneID)
    }
    do {
      selection = try recorderType.selection(source: source, microphoneID: microphoneID)
    } catch {
      selection = nil
      deviceProblem = error.localizedDescription
    }
    if source == .mic { micSelection = selection }
  }

  func prepareMeeting() {
    show(.meeting)
    refreshDevices()
  }

  func startMeeting() {
    guard page == .meeting else {
      prepareMeeting()
      return
    }
    start(meeting: true)
  }

  func recordFromWorkspace() {
    if page != .dictation { show(.dictation) }
    startDictation()
  }

  func startDictation() { start(meeting: false) }

  private func start(meeting: Bool) {
    guard !closed, !confirming, !presentingStrip else { return }
    guard phase == .idle else {
      presentingStrip = true
      if presentRecorder?() != true { presentWindow?() }
      presentingStrip = false
      return
    }
    let destination: Page = meeting ? .meeting : .dictation
    guard recovering == nil else {
      show(.library)
      return
    }
    if !meeting && !canStartDictation {
      showLast()
      return
    }
    guard let plan, plan.cached else {
      show(destination)
      return
    }
    let approved = meeting ? selection : micSelection
    let requested = meeting ? source : .mic
    let devices: AudioSelection
    do {
      devices = try recorderType.selection(source: requested, microphoneID: microphoneID)
    } catch {
      show(destination)
      refreshDevices()
      problem = error.localizedDescription
      return
    }
    guard devices == approved else {
      show(destination)
      refreshDevices()
      problem = "The audio devices changed. Check the new selection and start again."
      return
    }

    let id = UUID()
    let session = Session(
      meeting: meeting, plan: plan, saveDictations: saveDictations,
      keepDictationAudio: keepDictationAudio)
    let directory = (session.temporary ? temporaryFolder : meetingFolder)
      .appendingPathComponent(id.uuidString, isDirectory: true)
    let current = Take(
      id: id, directory: directory, session: session, recorder: recorderType.init(),
      source: requested)
    let idle = phase == .idle
    stripJob = nil
    take = current
    isMeeting = meeting
    audio = AudioStatus()
    problem = nil
    // Reserve the take before entering AppKit. Presenting a window can
    // synchronously dispatch another shortcut or a lock notification.
    phase = .starting
    presentingStrip = true
    let visible = presentRecorder?() == true
    presentingStrip = false
    let latest = try? recorderType.selection(source: requested, microphoneID: microphoneID)
    let sameDevices = approved == latest && (!meeting || source == requested)
    guard
      Safety.canStart(
        visible: visible, approved: phase == .starting && !closed,
        sameDevices: sameDevices, idle: idle)
    else {
      if !visible {
        problem = "Vox couldn’t show the recorder. Recording didn’t start."
      } else if !sameDevices {
        refreshDevices()
        problem = "The audio devices changed. Check the new selection and start again."
      }
      finishCapture(saved: false)
      if !closed { show(destination) }
      return
    }
    current.recorder.onStatus = { [weak self] status in
      guard let self, self.take?.id == id else { return }
      self.audio = status
    }
    current.recorder.onExhausted = { [weak self] in
      guard let self, self.take?.id == id else { return }
      self.stop()
    }
    transition = Task {
      do {
        try Task.checkCancellation()
        try session.prepare(directory)
        try await current.recorder.start(devices, directory: directory)
        transition = nil
        if phase == .stopping { finalize(current) } else { phase = .recording }
      } catch {
        await current.recorder.cancel()
        if !Task.isCancelled { problem = error.localizedDescription }
        library.removeSession(directory)
        finishCapture(saved: false)
        if !closed && problem != nil { show(destination) }
      }
    }
  }

  func togglePause() {
    guard let take, transition == nil, phase == .recording || phase == .paused else { return }
    let pause = phase == .recording
    transition = Task {
      do {
        try Task.checkCancellation()
        if pause { try await take.recorder.pause() } else { try await take.recorder.resume() }
        if phase != .stopping { phase = pause ? .paused : .recording }
      } catch {
        if !Task.isCancelled {
          problem = error.localizedDescription
          presentWindow?()
        }
      }
      transition = nil
      if phase == .stopping { finalize(take) }
    }
  }

  func stop() {
    guard let take, phase != .stopping else { return }
    let starting = phase == .starting
    phase = .stopping
    if let transition { transition.cancel() } else if !starting { finalize(take) }
  }

  func interrupted() {
    discarding = false
    hideResult()
    stop()
  }

  func discardRecording() {
    guard take != nil, phase == .recording || phase == .paused else { return }
    discarding = true
    stop()
  }

  private func finalize(_ take: Take) {
    transition = Task {
      do {
        let result = try await take.recorder.stop()
        if discarding,
          confirm(
            isMeeting ? "Discard this meeting?" : "Discard this dictation?",
            "Recording has stopped. Discard deletes the audio without transcribing it.",
            action: "Discard", destructive: true, cancel: "Keep and transcribe"), discarding
        {
          if !library.removeSession(take.directory) { recoveries.append(take.directory) }
          finishCapture(saved: false)
          return
        }
        if !isMeeting {
          if let last = lastDictation, last.temporary {
            previousID = last.id
            previousDelivery = delivery
          }
          stripJob = take.id
          showingNewRecording = false
          setLast(take.id)
        }
        enqueueRecording(take.id, session: take.session, result: result)
        if isMeeting && page == .meeting {
          selectedID = take.id
          libraryFilter = .all
          libraryQuery = ""
          page = .library
        }
        finishCapture(saved: true)
      } catch let error as NoAudioSamples {
        problem = error.localizedDescription
        library.removeSession(take.directory)
        finishCapture(saved: false)
        if !closed { show(take.session.kind == .meeting ? .meeting : .dictation) }
      } catch {
        problem =
          "Vox couldn’t finish saving. Recover the recording in Library. \(error.localizedDescription)"
        recoveries.append(take.directory)
        finishCapture(saved: false)
        if !closed { showAttention() }
      }
    }
  }

  private func enqueueRecording(_ id: UUID, session: Session, result: AudioResult) {
    library.enqueue(
      id: id, url: result.url, kind: session.kind, plan: session.plan,
      warnings: result.warnings, temporary: session.temporary, keepAudio: session.keepAudio)
  }

  private func finishCapture(saved: Bool) {
    transition = nil
    take = nil
    discarding = false
    isMeeting = false
    phase = .idle
    if closed { library.shutdown() }
    if stripJob != nil && !closed {
      _ = presentRecorder?()
    } else {
      hideRecorder?()
    }
    onStopped?(saved)
  }

  @discardableResult
  func scanRecoveries() -> Bool {
    var indexed = Set(library.entries.map(\.id))
    if let take { indexed.insert(take.id) }
    var found: [URL] = []
    do {
      found = try Session.interrupted(in: meetingFolder, excluding: indexed)
    } catch {
      problem = "Vox couldn’t check for interrupted meetings. \(error.localizedDescription)"
    }
    do {
      recoveries = found + (try library.temporaryRecoveries(excluding: indexed))
      return true
    } catch {
      problem = "Vox couldn’t check temporary recordings. \(error.localizedDescription)"
      recoveries = found + recoveries.filter { $0.deletingLastPathComponent() == temporaryFolder }
      return false
    }
  }

  func recover(_ directory: URL) {
    guard recoveries.contains(directory), let id = UUID(uuidString: directory.lastPathComponent),
      !closed, !confirming, busy == nil, phase == .idle
    else { return }
    let temporary =
      directory.deletingLastPathComponent().standardizedFileURL
      == temporaryFolder.standardizedFileURL
    let session: Session
    do {
      let intent = try Session.read(directory)
      guard intent.temporary == temporary,
        intent.kind == .dictation || (!temporary && intent.kind == .meeting)
      else {
        throw CocoaError(.fileReadCorruptFile)
      }
      session = intent
    } catch {
      guard let plan, plan.cached else {
        problem = "The recording settings are missing. Choose a downloaded model and try again."
        return
      }
      let detail =
        temporary
        ? "Recover as a temporary dictation with the selected model?"
        : "Recover as a meeting with the selected model? Vox will keep the audio in Library."
      guard confirm("The recording settings are missing.", detail, action: "Recover"),
        self.plan == plan, !closed, busy == nil, recoveries.contains(directory)
      else { return }
      session = Session(
        meeting: !temporary, plan: plan, saveDictations: false, keepDictationAudio: false)
    }
    if session.temporary && !canStartDictation {
      problem = "Copy, export or dismiss the last dictation before recovering this one."
      return
    }
    recovering = directory
    busy = "Recovering recording…"
    problem = nil
    Task {
      defer {
        recovering = nil
        busy = nil
        if !closed && plan == nil { requestPlan() }
      }
      do {
        let result = try await MacRecorder.recover(directory: directory)
        guard !closed else { return }
        recoveries.removeAll { $0 == directory }
        if session.temporary {
          if let last = lastDictation, last.temporary {
            previousID = last.id
            previousDelivery = delivery
          }
          hideResult()
          showingNewRecording = false
          setLast(id)
        }
        enqueueRecording(id, session: session, result: result)
        if session.temporary { showLast() } else { openLibrary(id) }
      } catch let error as NoAudioSamples {
        problem = error.localizedDescription
      } catch {
        problem = "The recording is still available for recovery. \(error.localizedDescription)"
      }
    }
  }

  func discard(_ directory: URL) {
    guard recoveries.contains(directory), recovering != directory,
      confirm(
        "Discard this recording?", "This deletes the interrupted recording from this Mac.",
        action: "Discard", destructive: true),
      recoveries.contains(directory), recovering != directory
    else { return }
    library.removeSession(directory)
    scanRecoveries()
  }

  func shutdown() {
    closed = true
    work?.cancel()
    catalog?.cancel()
    if phase == .idle { library.shutdown() } else { stop() }
  }
}
