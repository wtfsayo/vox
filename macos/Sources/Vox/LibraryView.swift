import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension JobState {
  var displayName: String {
    switch self {
    case .queued: "Waiting to transcribe"
    case .processing: "Transcribing on this Mac"
    case .ready: "Text ready"
    case .failed: "Transcription failed"
    case .cancelled: "Transcription cancelled"
    }
  }

  fileprivate var symbol: String {
    switch self {
    case .queued: "clock"
    case .processing: "waveform"
    case .ready: "checkmark.circle"
    case .failed: "exclamationmark.triangle"
    case .cancelled: "xmark.circle"
    }
  }
}

struct LibraryView: View {
  static let splitWidth: CGFloat = 740
  @ObservedObject var model: AppModel
  let split: Bool
  var motion = VoxMotion()

  var body: some View {
    let selected =
      model.page == .library
      ? model.library.entries.first { $0.id == model.selectedID && !$0.temporary } : nil
    if model.page == .library {
      if model.reviewingBatch {
        LibraryBatch(model: model)
      } else {
        ZStack {
          Group {
            if let selected {
              EntryReview(model: model, entry: selected, lastTake: false, split: split)
            }
          }
          .id(selected?.id)
          .transition(
            .asymmetric(
              insertion: split ? .opacity : motion.entrance(from: 18), removal: .identity))
        }
        .animation(split ? motion.selection : motion.page, value: selected?.id)
      }
    } else if model.phase != .idle {
      RecorderDisplay(model: model, reduceMotion: motion.reduced)
    } else {
      idleRecorder(split: split)
    }
  }

  @ViewBuilder private func idleRecorder(split: Bool) -> some View {
    if model.page != .meeting, !model.showingNewRecording, let take = model.lastDictation {
      EntryReview(model: model, entry: take, lastTake: true, split: split).id(take.id)
    } else {
      Studio(model: model, split: split)
    }
  }
}

extension LibraryFilter {
  var title: String {
    switch self {
    case .dictations: "Dictations"
    case .meetings: "Meetings"
    case .files: "Files"
    case .attention: "Needs attention"
    case .all: "All"
    }
  }

  var symbol: String {
    switch self {
    case .dictations: "mic.fill"
    case .meetings: "person.2.fill"
    case .files: "doc.fill"
    case .attention: "exclamationmark.triangle.fill"
    case .all: "tray.fill"
    }
  }

  func includes(_ entry: LibraryEntry, unavailable: Set<URL>) -> Bool {
    guard !entry.temporary else { return false }
    switch self {
    case .dictations: return entry.kind == .dictation
    case .meetings: return entry.kind == .meeting
    case .files: return entry.kind == .file
    case .attention:
      return entry.state == .failed || entry.state == .cancelled || !entry.warnings.isEmpty
        || entry.audio.map(unavailable.contains) == true
    case .all: return true
    }
  }
}

struct LibraryResults {
  private(set) var visible: [LibraryEntry] = []
  private(set) var count = 0
  private(set) var firstMatch: UUID?
  private(set) var pinnedID: UUID?

  init(
    entries: [LibraryEntry], filter: LibraryFilter, query: String,
    selectedID: UUID?, unavailable: Set<URL>
  ) {
    for entry in entries {
      let included = filter.includes(entry, unavailable: unavailable)
      if included && entry.matches(query) {
        count += 1
        if firstMatch == nil { firstMatch = entry.id }
      } else if Safety.pinLibraryRow(
        temporary: entry.temporary, selected: entry.id == selectedID,
        included: included, attention: filter == .attention
      ) {
        pinnedID = entry.id
      } else {
        continue
      }
      visible.append(entry)
    }
  }
}

struct LibrarySourceList: View {
  private enum Selection: Hashable {
    case pending
    case entry(UUID)
  }

  @ObservedObject var model: AppModel
  let sidebar: Bool
  let results: LibraryResults
  let unavailable: Set<URL>
  @Binding var focusSearch: Bool
  @FocusState private var resultsFocused: Bool
  @State private var today = Calendar.current.startOfDay(for: .now)

  private var query: String { model.libraryQuery }

  private var selection: Binding<Selection?> {
    Binding {
      guard model.page == .library else { return nil }
      return model.reviewingBatch ? .pending : model.selectedID.map(Selection.entry)
    } set: { value in
      switch value {
      case .pending:
        model.reviewFiles()
      case .entry(let id):
        model.selectedID = id
        if model.page != .library { model.show(.library) }
      case nil:
        if model.page == .library { model.browseLibrary() }
      }
    }
  }

  private typealias Day = (date: Date, entries: [LibraryEntry])

  private var searchText: Binding<String> {
    Binding {
      model.libraryQuery
    } set: { text in
      if model.page != .library || model.reviewingBatch { model.showLibraryOverview() }
      model.libraryQuery = text
    }
  }

  private func days(_ entries: [LibraryEntry]) -> [Day] {
    let calendar = Calendar.current
    return Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }
      .map { (date: $0.key, entries: $0.value) }
      .sorted { $0.date > $1.date }
  }

  private func dayTitle(_ date: Date) -> String {
    if date == today { return "Today" }
    if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
    return date.formatted(date: .abbreviated, time: .omitted)
  }

  private var emptyResults: some View {
    let message =
      switch model.libraryFilter {
      case .dictations: "No saved dictations"
      case .meetings: "No saved meetings"
      case .files: "No imported files"
      case .attention: "No saved items need attention"
      case .all: "No saved items"
      }
    return Text(query.isEmpty ? message : "No matches").foregroundStyle(.primary)
  }

  private func summary(_ results: LibraryResults) -> String {
    let count = results.count
    if !query.isEmpty { return count == 1 ? "1 match" : "\(count.formatted()) matches" }
    if model.libraryFilter == .attention {
      let issues = count + model.recoveries.count
      return issues == 1 ? "1 needs attention" : "\(issues.formatted()) need attention"
    }
    let total = count == 1 ? "1 saved item" : "\(count.formatted()) saved items"
    guard model.libraryFilter == .all else { return total }
    let issues =
      model.recoveries.count
      + results.visible.count {
        LibraryFilter.attention.includes($0, unavailable: unavailable)
      }
    guard issues > 0 else { return total }
    return total + (issues == 1 ? ", 1 needs attention" : ", \(issues.formatted()) need attention")
  }

  private func choose(_ filter: LibraryFilter) {
    model.libraryFilter = filter
    model.showLibraryOverview()
  }

  var body: some View {
    let currentQuery = query
    let sections = days(results.visible)
    let subtitle = summary(results)
    VStack(spacing: 0) {
      VStack(spacing: 8) {
        LibrarySearchField(text: searchText, focusRequested: $focusSearch) { submittedQuery in
          if let submittedQuery {
            let first =
              submittedQuery == currentQuery
              ? results.firstMatch
              : model.library.entries.first {
                model.libraryFilter.includes($0, unavailable: unavailable)
                  && $0.matches(submittedQuery)
              }?.id
            if let first { selection.wrappedValue = .entry(first) }
          }
          resultsFocused = true
        }
        VStack(alignment: .leading, spacing: 1) {
          Text("Library").font(.headline)
          Text(subtitle).font(.subheadline).monospacedDigit().lineLimit(1).help(subtitle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
        .padding(.vertical, 3)
        LibraryFilters(selection: model.libraryFilter, choose: choose)
      }
      .padding(12)
      if sidebar {
        recordings(sections, results: results).listStyle(.sidebar)
        Button("Settings", systemImage: "gearshape") { model.presentSettings?() }
          .buttonStyle(.borderless)
          .foregroundStyle(.primary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
      } else {
        recordings(sections, results: results).listStyle(.inset)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
      today = Calendar.current.startOfDay(for: .now)
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      today = Calendar.current.startOfDay(for: .now)
    }
  }

  private func recordings(_ sections: [Day], results: LibraryResults) -> some View {
    List(selection: selection) {
      if query.isEmpty && !model.pendingFiles.isEmpty
        && (model.libraryFilter == .all || model.libraryFilter == .files)
      {
        Label("Pending files", systemImage: "tray.full")
          .badge(model.pendingFiles.count)
          .tag(Selection.pending)
      }
      if query.isEmpty && !model.recoveries.isEmpty
        && (model.libraryFilter == .all || model.libraryFilter == .attention)
      {
        if sidebar {
          Button("Interrupted recordings", systemImage: "waveform.badge.exclamationmark") {
            model.showAttention()
          }
          .badge(model.recoveries.count)
          .selectionDisabled()
        } else {
          Section {
            ForEach(model.recoveries, id: \.self) { directory in
              InterruptedAudio(model: model, directory: directory)
                .selectionDisabled()
            }
          } header: {
            Text("Interrupted recordings").foregroundStyle(.primary)
          }
        }
      }
      ForEach(sections, id: \.date) { day in
        Section {
          ForEach(day.entries) { entry in
            LibraryRow(
              entry: entry, query: query, missing: entry.audio.map(unavailable.contains) == true,
              pinned: entry.id == results.pinnedID
            )
            .tag(Selection.entry(entry.id))
          }
        } header: {
          Text(dayTitle(day.date)).foregroundStyle(.primary)
        }
      }
      if results.visible.isEmpty && (!query.isEmpty || model.libraryFilter != .all)
        && (model.recoveries.isEmpty || model.libraryFilter != .attention || !query.isEmpty)
      {
        emptyResults.selectionDisabled()
      }
    }
    .focused($resultsFocused)
    .accessibilityLabel("Saved items and queue")
    .overlay {
      if sections.isEmpty && model.pendingFiles.isEmpty && model.recoveries.isEmpty
        && query.isEmpty && model.libraryFilter == .all
      {
        ContentUnavailableView {
          Label("No saved recordings", systemImage: "waveform").foregroundStyle(.primary)
        } description: {
          Text("Drop audio or video here to transcribe it on this Mac.").foregroundStyle(.primary)
        }
      }
    }
  }
}

// Keep search in the list in both columns. The compact detail has no sidebar
// search placement, and automatic placement would add a window toolbar item.
private struct LibrarySearchField: NSViewRepresentable {
  @Binding var text: String
  @Binding var focusRequested: Bool
  var onSubmit: (String?) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSSearchField {
    let field = NSSearchField()
    field.delegate = context.coordinator
    field.target = context.coordinator
    field.action = #selector(Coordinator.searchAction(_:))
    field.placeholderString = "Search"
    field.setAccessibilityLabel("Search text and titles")
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }

  func updateNSView(_ field: NSSearchField, context: Context) {
    context.coordinator.parent = self
    if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
      field.stringValue = text
    }
    if focusRequested {
      DispatchQueue.main.async { [weak field] in
        guard focusRequested, let field, let window = field.window,
          !field.isHiddenOrHasHiddenAncestor
        else { return }
        window.makeFirstResponder(field)
        focusRequested = false
      }
    }
  }

  final class Coordinator: NSObject, NSSearchFieldDelegate {
    var parent: LibrarySearchField

    init(_ parent: LibrarySearchField) {
      self.parent = parent
    }

    @objc func searchAction(_ sender: NSSearchField) {
      if sender.stringValue != parent.text { parent.text = sender.stringValue }
    }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSSearchField,
        field.stringValue != parent.text
      else { return }
      parent.text = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector)
      -> Bool
    {
      guard !textView.hasMarkedText() else { return false }
      if commandSelector == #selector(NSResponder.insertNewline(_:)) {
        if parent.text != textView.string { parent.text = textView.string }
        let query = textView.string
        control.window?.makeFirstResponder(nil)
        parent.onSubmit(query)
        return true
      }
      if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
        (control as? NSSearchField)?.stringValue = ""
        if !parent.text.isEmpty { parent.text = "" }
        control.window?.makeFirstResponder(nil)
        parent.onSubmit(nil)
        return true
      }
      return false
    }
  }
}

private struct LibraryRow: View {
  let entry: LibraryEntry
  let query: String
  let missing: Bool
  let pinned: Bool
  @Environment(\.controlActiveState) private var activeState

  private func excerpt(in text: String) -> String? {
    guard !query.isEmpty, let match = text.localizedStandardRange(of: query) else { return nil }
    let start =
      text.index(match.lowerBound, offsetBy: -8, limitedBy: text.startIndex)
      ?? text.startIndex
    let snippet = text[start...].prefix(120)
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return start == text.startIndex ? snippet : "…\(snippet)"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(entry.displayTitle)
        .fontWeight(.medium)
        .lineLimit(1)
        .truncationMode(entry.kind == .file ? .middle : .tail)
        .help(entry.title)
      let snippet =
        excerpt(in: entry.text)
        ?? entry.previousText.flatMap { excerpt(in: $0) }.map { "Previous text: \($0)" }
      if pinned && !query.isEmpty {
        Text("Outside search results").font(.caption).lineLimit(1)
      } else if let snippet {
        Text(snippet).font(.caption).lineLimit(1)
      }
      Group {
        if entry.state != .ready {
          Text(entry.state.displayName)
        } else if missing {
          Text("Audio unavailable")
        } else if !entry.warnings.isEmpty {
          Text("Audio warning")
        } else if pinned && query.isEmpty {
          Text("No longer needs attention")
        } else if snippet == nil && !pinned {
          Text("\(entry.kindName) · \(entry.date, style: .time)")
        }
      }
      .font(.caption)
      .lineLimit(1)
    }
    .foregroundColor(activeState == .inactive ? .primary : nil)
    .accessibilityElement(children: .combine)
  }
}

extension LibraryEntry {
  fileprivate var kindName: String {
    switch kind {
    case .meeting: "Meeting"
    case .dictation: "Dictation"
    case .file: "File"
    }
  }

  fileprivate var hasGeneratedTitle: Bool { kind != .file && title.hasPrefix(kindName + " · ") }

  var displayTitle: String {
    guard hasGeneratedTitle else { return title }
    let line = text.drop(while: \.isWhitespace).prefix(120).prefix { !$0.isNewline }
    guard !line.isEmpty else { return kindName }
    var end = line.endIndex
    line.enumerateSubstrings(
      in: line.startIndex..<end, options: [.bySentences, .substringNotRequired]
    ) {
      _, range, _, stop in
      end = range.upperBound
      stop = true
    }
    return String(line[..<end])
  }
}

struct EntryReview: View {
  @ObservedObject var model: AppModel
  let entry: LibraryEntry
  let lastTake: Bool
  let split: Bool
  @State private var deleting = false
  @State private var restoring = false
  @State private var reviewingPrevious = false
  @State private var retrying = false
  @State private var missing = false
  @State private var copied = false
  @State private var exported: URL?
  @State private var playbackError: String?
  @State private var playbackRevision = 0
  @State private var permission = AVCaptureDevice.authorizationStatus(for: .audio)
  @State private var draft = TranscriptDraft()
  @State private var saving = false
  @State private var replacing = false
  @State private var preparingRecording = false

  private var working: Bool { entry.state == .queued || entry.state == .processing }
  private var needsRetry: Bool { entry.state == .failed || entry.state == .cancelled }
  private var copyAllowed: Bool {
    !working && model.phase == .idle && entry.text.contains { !$0.isWhitespace }
  }

  private var missingInput: Bool {
    permission == .denied || permission == .restricted || model.dictationInput == nil
  }
  private var canRetry: Bool {
    model.canRetryTranscription && !working && entry.audio != nil && !missing
  }
  private var noSpeech: Bool {
    entry.state == .failed && entry.error?.hasPrefix("No speech found.") == true
  }

  private var deliveryHint: String {
    switch model.delivery {
    case .copied: "Copied to this Mac."
    case .exported: "Exported as plain text."
    case nil:
      entry.temporary ? "Copy or save before you record again or quit." : "Saved in Library."
    }
  }

  var body: some View {
    GeometryReader { area in
      reviewLayout(area.size)
    }
    .onChange(of: model.newRecordingPrompt, initial: true) { _, request in
      guard lastTake, request == entry.id else { return }
      model.newRecordingPrompt = nil
      draft.commit(edit)
      preparingRecording = true
    }
    .alert("Keep this dictation before continuing?", isPresented: $preparingRecording) {
      Button("Copy and continue") {
        guard model.lastDictation?.id == entry.id else { return }
        if model.copyEntry(entry.id) { model.newRecording() }
      }
      .disabled(!copyAllowed)
      Button(entry.audio == nil || missing ? "Save text only" : "Save text and audio") {
        save(keepAudio: entry.audio != nil && !missing, thenOpenRecorder: true)
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        model.library.syncEnabled
          ? "Saved text syncs with iCloud. Audio stays on this Mac. The microphone stays off."
          : "Copy the text or save this dictation in Library. The microphone stays off."
      )
    }
    .alert("Save dictation to Library?", isPresented: $saving) {
      if entry.audio != nil && !missing {
        Button("Save text and audio") { save(keepAudio: true) }
      }
      Button("Save text only") { save(keepAudio: false) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        model.library.syncEnabled
          ? "Text syncs with iCloud. Audio stays on this Mac. Saving text only removes the temporary recording."
          : "Saving text only removes the temporary recording. This won’t change how Vox saves future dictations."
      )
    }
    .alert("Copy this dictation before recording?", isPresented: $replacing) {
      Button("Copy and start dictation") {
        if model.copyEntry(entry.id) { model.recordFromWorkspace() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "The next successful dictation replaces this one. To keep it in Library, choose Cancel, then Save."
      )
    }
    .alert("Delete “\(entry.title)” from Vox?", isPresented: $deleting) {
      Button("Cancel", role: .cancel) {}
      Button("Delete", role: .destructive) { model.library.delete(entry.id) }
    } message: {
      Text(deletionMessage)
    }
    .sheet(isPresented: $reviewingPrevious) {
      if let previous = entry.previousText { previousVersion(previous) }
    }
    .onChange(of: entry.audio, initial: true) { _, _ in checkAudio() }
    .onChange(of: entry.state) { _, _ in
      retrying = false
      if needsRetry { checkAudio() }
    }
    .onChange(of: model.phase) { _, phase in
      if phase != .idle { retrying = false }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      checkAudio()
      if lastTake { permission = AVCaptureDevice.authorizationStatus(for: .audio) }
    }
    .onChange(of: entry.text) { _, _ in
      copied = false
      exported = nil
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if (!lastTake || needsRetry) && entry.hasTranscript { copyButton }
        TranscribeFilesButton(model: model)
        moreMenu
      }
    }
  }

  private var metadataText: String {
    let calendar = Calendar.current
    let time = entry.date.formatted(date: .omitted, time: .shortened)
    let day =
      calendar.isDateInToday(entry.date)
      ? "Today"
      : calendar.isDateInYesterday(entry.date)
        ? "Yesterday"
        : entry.date.formatted(date: .abbreviated, time: .omitted)
    return entry.hasGeneratedTitle ? "\(day) at \(time)" : "\(day) at \(time) · \(entry.kindName)"
  }

  private func reviewLayout(_ size: CGSize) -> some View {
    let short = size.height < 500
    let narrow = size.width < 440
    let margin: CGFloat = lastTake ? (narrow ? 24 : 37) : (split ? 18 : narrow ? 30 : 44)
    let gap: CGFloat = short ? 12 : 24
    return VStack(spacing: 0) {
      GeometryReader { viewport in
        ScrollViewReader { scroll in
          ScrollView {
            VStack(alignment: .leading, spacing: gap) {
              reviewHeader
                .id(entry.id)
                .contextMenu { actions }
              notices
              if entry.hasTranscript {
                transcript
                  .frame(minHeight: 100, maxHeight: .infinity, alignment: .topLeading)
              }
              if lastTake {
                if let previous = model.previousDictation {
                  DisclosureGroup("Previous dictation") {
                    Text(previous.text).textSelection(.enabled)
                      .frame(maxWidth: .infinity, alignment: .leading)
                  }
                }
                if entry.state == .ready {
                  if model.plan?.cached != true { TranscriptionSetup(model: model) }
                  if missingInput { MicrophonePicker(model: model) }
                }
              }
            }
            .padding(.horizontal, margin)
            .padding(.top, short ? 8 : lastTake ? 32 : 12)
            .padding(.bottom, gap)
            .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .topLeading)
          }
          .scrollBounceBehavior(.basedOnSize)
          .onChange(of: model.reviewRequest, initial: true) { _, request in
            if request == entry.id {
              scroll.scrollTo(entry.id, anchor: .top)
              model.reviewRequest = nil
            }
          }
        }
      }
      if let audio = entry.audio {
        audioControls(audio)
          .padding(.horizontal, lastTake ? margin : split ? 0 : narrow ? 16 : 28)
          .padding(.top, 8)
      }
      if lastTake && entry.state == .ready {
        dictationActions(short: short)
          .padding(.horizontal, margin)
          .padding(.top, gap)
      }
    }
    .padding(.bottom, short ? 16 : 32)
    .frame(maxWidth: split ? 566 : 718)
    .frame(maxWidth: .infinity)
    .padding(.trailing, split && !lastTake ? 14 : 0)
  }

  @ViewBuilder private var reviewHeader: some View {
    if lastTake {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 8) {
          Text("Last dictation")
            .font(.system(size: 31, weight: .bold))
            .lineLimit(1).minimumScaleFactor(0.75).accessibilityAddTraits(.isHeader)
          HStack(spacing: 8) {
            Label(
              entry.temporary ? "Temporary" : "Saved",
              systemImage: entry.temporary ? "lock" : "folder")
            Text("·")
            Text(entry.date, style: Calendar.current.isDateInToday(entry.date) ? .time : .date)
          }
          .font(.system(size: 15)).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        if entry.temporary && entry.hasTranscript && !working {
          Button {
            draft.commit(edit)
            saving = true
          } label: {
            Label("Save", systemImage: "folder")
          }.voxToolbarButton()
            .disabled(model.phase != .idle)
            .help("Save this dictation to Library").keyboardShortcut("s")
        }
      }
    } else {
      VStack(alignment: .leading, spacing: 8) {
        Text(entry.hasGeneratedTitle ? entry.kindName : entry.title)
          .font(.system(size: split ? 36 : 34, weight: .bold))
          .lineLimit(2).help(entry.title).accessibilityAddTraits(.isHeader)
        Text(metadataText)
          .font(.system(size: 16)).foregroundStyle(.secondary)
      }
    }
  }

  private func dictationActions(short: Bool) -> some View {
    VStack(spacing: short ? 12 : 24) {
      Text(deliveryHint).font(.system(size: 15)).foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
      HStack(spacing: 12) {
        Button {
          draft.commit(edit)
          if model.canStartDictation {
            model.recordFromWorkspace()
          } else {
            replacing = true
          }
        } label: {
          Label("New dictation", systemImage: "mic")
        }
        .voxAction(primary: false, height: short ? 48 : 60)
        .disabled(
          missingInput || model.busy != nil || model.phase != .idle || model.plan?.cached != true
            || (!model.canStartDictation && !copyAllowed))
        copyButton.voxAction(primary: true, height: short ? 48 : 60)
      }
    }
  }

  private func save(keepAudio: Bool, thenOpenRecorder: Bool = false) {
    guard model.phase == .idle, model.lastDictation?.id == entry.id else { return }
    model.library.saveDictation(entry.id, keepAudio: keepAudio)
    if model.lastDictation?.temporary == false {
      model.hideResult()
      AccessibilityNotification.Announcement("Dictation saved in Library").post()
      if thenOpenRecorder { model.newRecording() }
    }
  }

  @ViewBuilder private var notices: some View {
    if working {
      HStack {
        ProgressView().controlSize(.small).accessibilityHidden(true)
        Text(entry.state.displayName)
        Spacer(minLength: 0)
        Button("Cancel") { model.library.cancel(entry.id) }.voxSecondary()
      }
    } else if needsRetry {
      VStack(alignment: .leading, spacing: 10) {
        Label(
          noSpeech ? "No speech detected" : entry.state.displayName,
          systemImage: entry.state.symbol
        )
        .font(.headline)
        recoveryMessage.foregroundStyle(.secondary)
        HStack(spacing: 12) {
          if entry.audio != nil && !missing {
            Button("Retry…", systemImage: "arrow.clockwise") { retrying = true }
              .voxPrimary()
              .disabled(!canRetry)
              .help(canRetry ? "Choose a language and mode" : "Retry when Vox is idle")
              .popover(isPresented: $retrying) { retryOptions }
          }
          Button(lastTake ? "Dismiss…" : "Dismiss") {
            draft.commit(edit)
            if lastTake { model.dismissLast() } else { model.browseLibrary() }
          }
          .voxSecondary()
          .disabled(lastTake && model.phase != .idle)
        }
      }
    } else if let error = entry.error {
      fileError(error)
    }
    if !missing, model.phase == .idle, let playbackError, let url = entry.audio {
      VStack(alignment: .leading, spacing: 6) {
        fileError(playbackError)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
          .buttonStyle(.link)
      }
    }
    ForEach(entry.warnings.indices, id: \.self) { index in
      Label(entry.warnings[index], systemImage: "exclamationmark.triangle")
    }
    if let exported {
      Button {
        NSWorkspace.shared.activateFileViewerSelecting([exported])
      } label: {
        Label("Show \(exported.lastPathComponent) in Finder", systemImage: "folder")
          .lineLimit(1).truncationMode(.middle)
      }
      .buttonStyle(.link).help(exported.lastPathComponent)
    }
  }

  @ViewBuilder private var recoveryMessage: some View {
    if entry.audio == nil {
      Text("Retry requires the original audio. Open the file on this Mac to transcribe it.")
    } else if missing {
      Text("Locate the original audio or video to retry.")
    } else if noSpeech {
      if entry.error?.contains("The audio was silent.") == true {
        Text("The recording was silent. Check the input before recording again.")
      } else {
        Text("Listen for speech, then choose the spoken language in Retry.")
      }
    } else if let error = entry.error, !error.isEmpty,
      error != "Can’t read the recording. Locate the file, then retry."
    {
      fileError(error)
    } else if entry.hasTranscript {
      Text("Your text is still here. Retry to transcribe the audio again.")
    } else {
      Text("The audio is available. Retry to choose a language and mode.")
    }
  }

  @ViewBuilder private var moreMenu: some View {
    let menu = Menu("More actions", systemImage: "ellipsis.circle") { actions }
      .labelStyle(.iconOnly)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("More actions")
    if needsRetry {
      menu
    } else {
      menu.popover(isPresented: $retrying) { retryOptions }
    }
  }

  private var copyButton: some View {
    Button {
      draft.commit(edit)
      copied = model.copyEntry(entry.id)
      if copied { AccessibilityNotification.Announcement("Transcript copied").post() }
    } label: {
      Label(
        copied ? "Copied" : lastTake ? "Copy text" : "Copy",
        systemImage: copied ? "checkmark" : "doc.on.doc")
    }
    .disabled(!copyAllowed)
    .keyboardShortcut("c", modifiers: [.shift, .command])
    .help("Copy the full transcript (⇧⌘C)")
    .task(id: copied) {
      guard copied else { return }
      try? await Task.sleep(for: .seconds(1.5))
      if !Task.isCancelled { copied = false }
    }
  }

  @ViewBuilder
  private var actions: some View {
    if lastTake {
      Button("Record meeting…", systemImage: "person.2", action: model.prepareMeeting)
    }
    Text("\(entry.plan.engine) · \(entry.plan.language)")
    if entry.hasTranscript {
      Button("Export TXT…", systemImage: "square.and.arrow.up", action: export)
        .disabled(entry.text.isEmpty)
    }
    if let previous = entry.previousText, previous != entry.text {
      Button("View previous text…", systemImage: "clock.arrow.circlepath") {
        reviewingPrevious = true
      }
    }
    if let audio = entry.audio {
      if !needsRetry && canRetry {
        Button("Retry transcription…", systemImage: "arrow.clockwise") { retrying = true }
      }
      if !missing && (playbackError == nil || model.phase != .idle) {
        Button("Show in Finder", systemImage: "folder") {
          NSWorkspace.shared.activateFileViewerSelecting([audio])
        }
        .help(audio.path(percentEncoded: false))
      }
      if !working && !missing && (playbackError != nil || entry.kind == .file) {
        Button("Locate file…", systemImage: "magnifyingglass", action: locate)
          .disabled(model.phase != .idle)
      }
    }
    if !lastTake {
      Divider()
      Button("Delete…", systemImage: "trash", role: .destructive) { deleting = true }
    } else if !needsRetry {
      Divider()
      Button("Dismiss dictation…", action: model.dismissLast)
        .disabled(working || model.phase != .idle)
    }
  }

  private var transcript: some View {
    TranscriptEditor(
      text: entry.text, label: "Transcript",
      onEdit: working ? nil : edit, onCopyFailure: copyFailed, draft: draft,
      fontSize: lastTake ? 23 : 19
    )
  }

  private func previousVersion(_ previous: String) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Compare transcripts").voxTitle()
      VStack(alignment: .leading, spacing: 8) {
        Text("Current text").font(.headline)
        TranscriptEditor(
          text: entry.text, label: "Current text", onEdit: nil, onCopyFailure: copyFailed)
        Divider()
        Text("Previous text").font(.headline)
        TranscriptEditor(
          text: previous, label: "Previous text", onEdit: nil, onCopyFailure: copyFailed)
      }
      HStack {
        Button("Restore previous text…") { restoring = true }
          .disabled(working)
          .alert("Replace the current text?", isPresented: $restoring) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) {
              model.library.edit(entry.id, text: previous)
              reviewingPrevious = false
            }
          } message: {
            Text("Export any edits you want to keep first.")
          }
        Spacer()
        Button("Done") { reviewingPrevious = false }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(20)
    .frame(minWidth: 360, idealWidth: 520, minHeight: 320, idealHeight: 460)
  }

  private func edit(_ text: String) { model.library.edit(entry.id, text: text) }
  private func copyFailed() {
    model.problem = "Couldn’t copy the selection. Your text is still here."
  }

  private func fileError(_ message: String) -> some View {
    let summary =
      entry.audio.map { url in
        message.replacingOccurrences(of: url.absoluteString, with: url.lastPathComponent)
          .replacingOccurrences(of: url.resolvingSymlinksInPath().path, with: url.lastPathComponent)
          .replacingOccurrences(of: url.path, with: url.lastPathComponent)
      } ?? message
    return Text(summary).fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled).help(message)
  }

  @ViewBuilder
  private func audioControls(_ url: URL) -> some View {
    if missing {
      HStack {
        Label {
          VStack(alignment: .leading, spacing: 2) {
            Text("Audio unavailable").font(.headline)
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
              .foregroundStyle(.secondary).help(url.path(percentEncoded: false))
          }
        } icon: {
          Image(systemName: "questionmark.folder")
        }
        Spacer(minLength: 0)
        if !working {
          Button("Locate file…", action: locate).voxPrimary()
            .fixedSize()
            .disabled(model.phase != .idle)
        }
      }
    } else if model.phase == .idle {
      AudioPlayback(url: url, error: $playbackError, compact: lastTake).id(playbackRevision)
    } else {
      Text("Playback is off while recording.").foregroundStyle(.secondary)
    }
  }

  private var retryOptions: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Retry transcription").font(.headline)
      if !entry.text.isEmpty {
        Text("If the retry succeeds, you can restore the previous text from More actions.")
          .foregroundStyle(.secondary)
      }
      TranscriptionSetup(model: model)
      HStack {
        Spacer()
        Button("Cancel") { retrying = false }.keyboardShortcut(.cancelAction)
        Button("Retry") {
          checkAudio()
          if missing {
            retrying = false
            return
          }
          guard canRetry, let plan = model.plan, plan.cached else { return }
          draft.commit(edit)
          retrying = false
          model.library.retry(entry.id, plan: plan)
        }
        .voxPrimary()
        .disabled(!canRetry || model.plan?.cached != true)
      }
    }
    .padding(16).frame(width: 344).fixedSize(horizontal: false, vertical: true)
  }

  private var deletionMessage: String {
    let copies =
      entry.kind == .file
      ? "Vox removes the library entry and its text versions."
      : "Vox removes the library entry, all text versions and any recording it keeps for this item."
    let sync =
      model.library.syncEnabled
      ? " This also deletes the synced transcript from iCloud. Audio on other Macs stays there."
      : ""
    return copies + sync
      + " This also cancels pending work. Originals you opened or located and exported files stay on disk."
  }

  private func checkAudio() {
    missing = entry.audio.map { !Library.readable($0) } ?? false
    if missing { retrying = false }
  }

  private func locate() {
    guard !working, model.phase == .idle else { return }
    let panel = NSOpenPanel()
    panel.title = "Locate audio or video"
    panel.prompt = "Locate"
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, model.phase == .idle, let url = panel.url,
      model.library.locate(entry.id, url: url)
    else { return }
    // Reselecting the same path can point to a repaired or replaced file.
    playbackRevision += 1
    playbackError = nil
    missing = false
  }

  private func export() {
    draft.commit(edit)
    let panel = NSSavePanel()
    panel.title = "Export plain text"
    panel.allowedContentTypes = [.plainText]
    panel.nameFieldStringValue = entry.title + ".txt"
    panel.message = "Choose a new name. Vox won’t overwrite an existing file."
    let destination = NewTextFile()
    panel.delegate = destination
    defer { withExtendedLifetime(destination) { panel.delegate = nil } }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try model.library.export(entry.id, to: url)
      model.didExport(entry.id)
      exported = url
    } catch { model.problem = error.localizedDescription }
  }
}

private final class NewTextFile: NSObject, NSOpenSavePanelDelegate {
  func panel(_ sender: Any, validate url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) {
      throw CocoaError(
        .fileWriteFileExists,
        userInfo: [NSLocalizedDescriptionKey: "That file already exists. Choose a new name."])
    }
  }
}
