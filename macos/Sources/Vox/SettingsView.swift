import AVFoundation
import AppKit
import SwiftUI

struct QuickSettingsView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Quick settings").font(.headline).accessibilityAddTraits(.isHeader)
      TranscriptionOptions(model: model)
      Divider()
      Toggle(isOn: $model.saveDictations) {
        Text("Save dictations in Library").frame(maxWidth: .infinity, alignment: .leading)
      }
      .disabled(model.phase != .idle)
      Toggle(isOn: $model.menuBarMode) {
        Text("Keep Vox in the menu bar").frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      Button {
        model.presentSettings?()
      } label: {
        HStack {
          Text("All Settings…")
          Spacer()
          Text("⌘,").foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }
    .toggleStyle(.switch)
    .padding(16)
    .frame(width: 300)
    .fixedSize(horizontal: false, vertical: true)
  }
}

struct SettingsView: View {
  enum Pane: String, CaseIterable {
    case general = "General"
    case transcription = "Transcription"
    case storage = "Storage"

    var symbol: String {
      switch self {
      case .general: "gearshape"
      case .transcription: "waveform"
      case .storage: "internaldrive"
      }
    }
  }

  @ObservedObject var model: AppModel
  var motion = VoxMotion()

  var body: some View {
    NavigationSplitView {
      List(Pane.allCases, id: \.self, selection: $model.settingsPane) { item in
        Label(item.rawValue, systemImage: item.symbol)
      }
      .listStyle(.sidebar)
      .frame(minWidth: 172)
      .navigationSplitViewColumnWidth(min: 172, ideal: 180, max: 200)
    } detail: {
      VStack(spacing: 0) {
        ZStack {
          Form {
            switch model.settingsPane {
            case .general: SystemPreferencesView(model: model)
            case .transcription: transcription
            case .storage: storage
            }
          }
          .formStyle(.grouped)
          .toggleStyle(.switch)
          .pickerStyle(.menu)
          .id(model.settingsPane)
          .transition(.opacity)
        }
        .animation(motion.selection, value: model.settingsPane)
        status
      }
      .navigationTitle(model.settingsPane.rawValue)
      .toolbar {
        if model.settingsPane == .transcription, model.plan != nil, model.setupProblem == nil,
          model.catalogProblem == nil, model.dictationInput != nil
        {
          ToolbarItem(placement: .primaryAction) {
            Button(
              "Check devices and model again", systemImage: "arrow.clockwise", action: model.refresh
            )
            .help("Check devices and model again")
            .disabled(model.phase != .idle || model.busy != nil)
          }
        }
      }
    }
  }

  @ViewBuilder private var transcription: some View {
    Section {
      MicrophonePicker(model: model)
      TranscriptionOptions(model: model)
    }
    if model.plan != nil || model.busy == nil {
      Section("Speech model") {
        ModelStatus(model: model)
      }
    }
  }

  @ViewBuilder private var storage: some View {
    Section("Dictation history") {
      VStack(alignment: .leading, spacing: 4) {
        Text(
          !model.saveDictations
            ? "Temporary" : model.keepDictationAudio ? "Save text and audio" : "Save text"
        )
        .fontWeight(.medium)
        Text(retention).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Toggle("Save new dictations in Library", isOn: $model.saveDictations)
      if model.saveDictations {
        Toggle("Keep audio after transcription", isOn: $model.keepDictationAudio)
      }
    }
    .disabled(model.phase != .idle)
    Section("iCloud") {
      if TranscriptSync.environment != nil {
        Toggle(
          "Sync saved transcripts",
          isOn: Binding(
            get: { model.library.syncEnabled }, set: model.library.setSync)
        )
        .disabled(model.library.connecting)
        Text(
          "Sync current text, titles, dates and transcription details across your Macs. Deletions sync too. Audio and temporary dictations stay on this Mac."
        )
        .font(.callout).foregroundStyle(.secondary)
        if model.library.connecting {
          ProgressView("Connecting to iCloud…").controlSize(.small)
        } else if let error = model.library.syncError {
          Text(error).foregroundStyle(.secondary).textSelection(.enabled)
          if model.library.syncEnabled {
            Button("Reconnect") { model.library.resumeSync() }
          }
        }
      } else {
        Text("Saved on this Mac. iCloud sync is unavailable.")
          .font(.callout).foregroundStyle(.secondary)
      }
    }
    Section("Meetings and files") {
      Text(
        "Vox keeps meeting recordings and transcripts until you delete them. Files you open stay in their original folders."
      )
    }
    Section("Clipboard") {
      Text("Vox copies text to this Mac’s clipboard. Clipboard managers can keep copies.")
    }
  }

  private var status: some View {
    Group {
      if let busy = model.busy {
        HStack {
          ProgressView().controlSize(.small)
          Text(busy)
          Spacer()
          if model.canCancelWork { Button("Cancel", action: model.cancelWork) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
      }
      if let problem = model.problem {
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange).accessibilityHidden(true)
          ViewThatFits(in: .vertical) {
            Text(problem).fixedSize(horizontal: false, vertical: true)
            ScrollView { Text(problem).frame(maxWidth: .infinity, alignment: .leading) }
              .frame(height: 72)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(maxHeight: 72)
          .textSelection(.enabled)
          if model.settingsPane != .transcription
            && (model.languages.isEmpty || model.plan?.cached != true)
          {
            Button("Transcription") { model.settingsPane = .transcription }
          }
          Button("Dismiss") { model.problem = nil }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
      }
    }
  }

  private var retention: String {
    if !model.saveDictations {
      return "Vox clears the dictation when you replace it successfully, dismiss it or quit."
    }
    return model.keepDictationAudio
      ? "Text and audio stay in Library until you delete them."
      : "Vox deletes audio after a successful transcription. If it fails or you cancel, the audio stays on this Mac for retry. Delete the dictation in Library to remove it."
  }
}

struct PrivacyButton: View {
  let title: String
  let pane: String

  var body: some View {
    Button {
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        NSWorkspace.shared.open(url)
      }
    } label: {
      HStack {
        Text(title).foregroundStyle(.primary)
        Spacer()
        Image(systemName: "arrow.up.forward").foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Open System Settings")
  }
}

struct MicrophoneMenu: View {
  @ObservedObject var model: AppModel

  var body: some View {
    Picker("Microphone", selection: $model.microphoneID) {
      Text("System default").tag("")
      if !model.microphoneID.isEmpty
        && !model.microphones.contains(where: { $0.id == model.microphoneID })
      {
        Text("Unavailable").tag(model.microphoneID).disabled(true)
      }
      ForEach(model.microphones) { device in
        Text(device.name).tag(device.id)
      }
    }
    .pickerStyle(.inline)
    .disabled(model.phase != .idle)
  }
}

struct MicrophonePicker: View {
  @ObservedObject var model: AppModel
  @State private var permission = AVCaptureDevice.authorizationStatus(for: .audio)

  var body: some View {
    let selected = model.microphones.first { $0.id == model.microphoneID }
    let missing = !model.microphoneID.isEmpty && selected == nil
    let automatic = model.dictationInput.map { "\($0.name) (default)" } ?? "System default"
    let current = model.microphoneID.isEmpty ? automatic : selected?.name ?? "Unavailable"
    VStack(alignment: .leading, spacing: 8) {
      LabeledContent("Microphone") {
        Menu {
          MicrophoneMenu(model: model)
        } label: {
          Text(current).lineLimit(1).truncationMode(.middle)
        }
        .frame(minWidth: 0, maxWidth: 260, alignment: .trailing)
        .help(current)
        .accessibilityLabel("Microphone")
        .accessibilityValue(current)
        .disabled(model.phase != .idle || model.microphones.isEmpty && !missing)
      }
      if permission == .denied {
        Text("Microphone access is off for Vox.")
        PrivacyButton(title: "Open Microphone Settings…", pane: "Privacy_Microphone")
      } else if permission == .restricted {
        Text("Microphone access is restricted on this Mac. You can still transcribe files.")
      } else if missing || model.dictationInput == nil {
        let cause = model.source == .system ? nil : model.deviceProblem
        DeviceProblem(
          model: model,
          message: cause
            ?? (missing
              ? "The selected microphone is disconnected." : "No microphone is available."))
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      let status = AVCaptureDevice.authorizationStatus(for: .audio)
      if permission != status {
        permission = status
        if model.phase == .idle { model.refreshDevices() }
      }
    }
  }
}

struct DeviceProblem: View {
  @ObservedObject var model: AppModel
  let message: String

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(message).fixedSize(horizontal: false, vertical: true)
      Button("Check devices again", systemImage: "arrow.clockwise", action: model.refreshDevices)
        .voxSecondary()
        .disabled(model.phase != .idle)
    }
  }
}

struct TranscriptionOptions: View {
  @ObservedObject var model: AppModel
  var review = false
  @State private var choosing = false
  @State private var hoveringLanguage = false
  @State private var hoveringMode = false

  private var language: String {
    model.languages.first { $0.code == model.language }?.name ?? model.language
  }

  var body: some View {
    if review { reviewBody } else { standardBody }
  }

  @ViewBuilder private var standardBody: some View {
    Group {
      LabeledContent("Spoken language") {
        Button("\(language)…") { choosing = true }
          .lineLimit(1)
          .help(language)
          .accessibilityLabel("Spoken language")
          .accessibilityValue(language)
          .disabled(model.languages.isEmpty)
          .popover(isPresented: $choosing) { LanguageSearch(model: model) }
          .frame(maxWidth: .infinity, alignment: .trailing)
      }
      if let problem = model.catalogProblem {
        VStack(alignment: .leading, spacing: 6) {
          Text(problem).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          Button("Retry loading languages", action: model.loadLanguages).voxSecondary()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      LabeledContent("Mode") {
        Picker("Mode", selection: $model.mode) {
          ForEach(VoxMode.allCases, id: \.self) { mode in
            Text(mode.rawValue.capitalized).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .disabled(model.phase != .idle || model.busy != nil)
  }

  @ViewBuilder private var reviewBody: some View {
    Group {
      VStack(spacing: 0) {
        Button {
          choosing = true
        } label: {
          reviewRow(icon: "globe", title: "Language", value: language, hovered: hoveringLanguage)
        }
        .buttonStyle(.plain)
        .onHover { hoveringLanguage = $0 }
        .help(language)
        .accessibilityLabel("Spoken language")
        .accessibilityValue(language)
        .disabled(model.languages.isEmpty)
        .popover(isPresented: $choosing) { LanguageSearch(model: model) }
        if model.language == "auto" {
          Text("Choose a language to change mode.")
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 48)
            .padding(.trailing, 16)
            .padding(.bottom, 12)
        } else {
          Divider().padding(.leading, 48).padding(.trailing, 16)
          Menu {
            Picker("Mode", selection: $model.mode) {
              ForEach(VoxMode.allCases, id: \.self) { mode in
                Text(mode.rawValue.capitalized).tag(mode)
              }
            }
            .pickerStyle(.inline)
            .labelsHidden()
          } label: {
            reviewRow(
              icon: "slider.horizontal.3", title: "Mode",
              value: model.mode.rawValue.capitalized, hovered: hoveringMode)
          }
          .menuStyle(.button)
          .buttonStyle(.plain)
          .menuIndicator(.hidden)
          .onHover { hoveringMode = $0 }
          .help("Mode")
          .accessibilityLabel("Mode")
          .accessibilityValue(model.mode.rawValue.capitalized)
        }
      }
      .background(.secondary.opacity(0.09))
      .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
      if let problem = model.catalogProblem {
        VStack(alignment: .leading, spacing: 6) {
          Text(problem).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          Button("Retry loading languages", action: model.loadLanguages).voxSecondary()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
      }
    }
    .disabled(model.phase != .idle || model.busy != nil)
  }

  private func reviewRow(icon: String, title: String, value: String, hovered: Bool) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon)
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 20)
        .accessibilityHidden(true)
      Text(title)
        .font(.system(size: 16, weight: .semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
      Spacer(minLength: 8)
      HStack(spacing: 6) {
        Text(value).lineLimit(1).truncationMode(.tail)
        chevron
      }
      .font(.system(size: 16, weight: .medium))
    }
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, minHeight: 50)
    .background(hovered ? Color.primary.opacity(0.05) : Color.clear)
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
  }

  private var chevron: some View {
    Image(systemName: "chevron.down")
      .font(.system(size: 10, weight: .semibold))
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
  }
}

struct LanguageSearch: View {
  @ObservedObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @State private var query = ""

  private var matches: (languages: [VoxLanguage], recentCount: Int) {
    if !query.isEmpty {
      return (
        model.languages.filter {
          $0.name.localizedStandardContains(query) || $0.code.localizedStandardContains(query)
        }, 0
      )
    }
    var seen = Set<String>()
    var ordered = model.recentLanguages.filter { seen.insert($0.code).inserted }
    let recentCount = ordered.count
    for language in model.languages where seen.insert(language.code).inserted {
      ordered.append(language)
    }
    return (ordered, recentCount)
  }

  var body: some View {
    let results = matches
    LanguageResults(
      query: $query, languages: results.languages, recentCount: results.recentCount,
      selected: model.language
    ) { code in
      model.language = code
      dismiss()
    }
    .padding(8)
    .frame(width: 260)
    .controlSize(.regular)
    .font(.body)
    .disabled(model.phase != .idle || model.busy != nil)
    .onExitCommand { dismiss() }
  }
}

private struct LanguageResults: View {
  @Binding var query: String
  let languages: [VoxLanguage]
  let recentCount: Int
  let selected: String
  let choose: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var active = 0
  @FocusState private var focusedRow: String?

  var body: some View {
    let index = languages.indices.contains(active) ? active : 0
    VStack(spacing: 8) {
      LanguageField(
        query: $query,
        move: { delta in
          active = max(0, min(active + delta, languages.count - 1))
        },
        submit: {
          if languages.indices.contains(active) { choose(languages[active].code) }
        }, cancel: { dismiss() }
      )
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 4)
      if languages.isEmpty {
        Text("No matching languages").foregroundStyle(.secondary).padding(.vertical, 8)
      } else {
        ScrollViewReader { scroll in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(languages) { language in
                VStack(alignment: .leading, spacing: 0) {
                  if recentCount > 0 && language == languages.first {
                    Text("Recent").font(.caption).foregroundStyle(.secondary).padding(4)
                  }
                  if recentCount > 0 && recentCount < languages.count
                    && language == languages[recentCount]
                  {
                    Divider().padding(.vertical, 4)
                  }
                  row(language, highlighted: language == languages[index])
                }
                .id(language.code)
              }
            }
          }
          .onChange(of: languages[index].code) { _, code in scroll.scrollTo(code) }
          .onChange(of: query) { _, _ in scroll.scrollTo(languages[0].code, anchor: .top) }
        }
        .frame(height: min(224, CGFloat(languages.count) * 26 + (recentCount == 0 ? 0 : 32)))
      }
    }
    .onChange(of: query) { active = 0 }
    .onChange(of: focusedRow) { _, code in
      if let code, let offset = languages.firstIndex(where: { $0.code == code }) { active = offset }
    }
  }

  private func row(_ language: VoxLanguage, highlighted: Bool) -> some View {
    Button {
      choose(language.code)
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "checkmark")
          .opacity(language.code == selected ? 1 : 0)
          .accessibilityHidden(true)
        Text(language.name).lineLimit(1)
        Spacer(minLength: 0)
        Text(language.code).font(.callout)
      }
      .padding(.horizontal, 4)
      .frame(maxWidth: .infinity, minHeight: 26)
      .foregroundStyle(
        highlighted ? Color(nsColor: .alternateSelectedControlTextColor) : Color.primary
      )
      .background(
        highlighted ? Color(nsColor: .selectedContentBackgroundColor) : Color.clear,
        in: RoundedRectangle(cornerRadius: 4)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .focused($focusedRow, equals: language.code)
    .help(language.name)
    .accessibilityAddTraits(highlighted ? .isSelected : [])
    .accessibilityValue(language.code == selected ? "Current language" : "")
  }
}

// Let AppKit interpret key bindings and input methods before handling list commands.
private struct LanguageField: NSViewRepresentable {
  @Binding var query: String
  var move: (Int) -> Void
  var submit: () -> Void
  var cancel: () -> Void
  @Environment(\.isEnabled) private var enabled

  final class Field: NSTextField {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window != nil else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        window?.makeFirstResponder(self)
      }
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> Field {
    let field = Field()
    field.isBezeled = true
    field.bezelStyle = .roundedBezel
    field.usesSingleLineMode = true
    field.placeholderString = "Search by language or code"
    field.setAccessibilityLabel("Search by language or code")
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    field.delegate = context.coordinator
    return field
  }

  func updateNSView(_ field: Field, context: Context) {
    context.coordinator.parent = self
    field.isEnabled = enabled
    if field.currentEditor() == nil && field.stringValue != query { field.stringValue = query }
  }

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: LanguageField

    init(_ parent: LanguageField) { self.parent = parent }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.query = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool
    {
      guard !textView.hasMarkedText() else { return false }
      switch command {
      case #selector(NSResponder.moveUp(_:)): parent.move(-1)
      case #selector(NSResponder.moveDown(_:)): parent.move(1)
      case #selector(NSResponder.insertNewline(_:)): parent.submit()
      case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
      default: return false
      }
      return true
    }
  }
}

struct ModelStatus: View {
  @ObservedObject var model: AppModel
  var review = false

  var body: some View {
    if let plan = model.plan {
      if review && plan.cached && model.setupProblem == nil {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 7) {
            Image(systemName: "checkmark.circle")
              .font(.system(size: 14, weight: .medium))
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text("\(name(for: plan.engine)) is ready on this Mac")
              .font(.system(size: 14))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
              .help(plan.engine)
              .accessibilityValue(plan.engine)
          }
          if let note = displayedNote(for: plan, review: true) {
            Text(note)
              .font(.system(size: 13))
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.busy != nil || model.phase != .idle)
      } else {
        planBody(plan)
      }
    } else if model.busy == nil
      && (model.setupProblem == nil || model.setupProblem != model.catalogProblem)
    {
      VStack(alignment: .leading, spacing: 8) {
        Text(model.setupProblem ?? "No speech model is selected.")
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        Button("Check again", action: model.retryModelCheck)
          .voxSecondary()
          .disabled(model.phase != .idle)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func planBody(_ plan: VoxPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text(name(for: plan.engine))
          .help(plan.engine)
          .accessibilityValue(plan.engine)
        Spacer(minLength: 0)
        if plan.cached {
          Label("Ready on this Mac", systemImage: "checkmark.circle")
            .foregroundStyle(.secondary)
        } else {
          Text(size(of: plan)).foregroundStyle(.secondary)
        }
      }
      if let problem = model.setupProblem {
        if review {
          ViewThatFits(in: .vertical) {
            Text(problem).fixedSize(horizontal: false, vertical: true)
            ScrollView { Text(problem).frame(maxWidth: .infinity, alignment: .leading) }
          }
          .frame(maxHeight: 48)
          .textSelection(.enabled)
        } else {
          Text(problem).textSelection(.enabled)
        }
      }
      if !plan.cached && model.busy == nil {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) { actions }.fixedSize()
          VStack(alignment: .leading, spacing: 4) { actions }
        }
      }
      if model.setupProblem == nil, let note = displayedNote(for: plan, review: review) {
        Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .disabled(model.busy != nil || model.phase != .idle)
  }

  private func isAuto(_ plan: VoxPlan) -> Bool {
    plan.language == "auto" || model.language == "auto"
  }

  private func displayedNote(for plan: VoxPlan, review: Bool) -> String? {
    if isAuto(plan), model.mode != .automatic {
      return review ? nil : "Choose a language to change mode."
    }
    return plan.note
  }

  @ViewBuilder private var actions: some View {
    let download = Button(
      model.setupProblem == nil ? "Download model…" : "Retry download…", action: model.download)
    if let other = model.alternative, other.cached {
      Button("Use installed \(name(for: other.engine))", action: model.useAlternative)
        .voxPrimary()
        .help(other.engine)
        .accessibilityValue(other.engine)
      download.voxSecondary()
    } else {
      download.voxPrimary()
    }
  }

  private func name(for engine: String) -> String {
    switch engine {
    case "nano": "Cohere Transcribe Nano"
    case "ultra": "Parakeet Ultra"
    case "parakeet": "Parakeet v3"
    case "whisper": "Whisper Turbo"
    case "whisper-tiny": "Whisper Tiny"
    case "whisper-cpu": "Whisper Tiny (CPU)"
    case "qwen": "Qwen3 ASR"
    case "tinyasr": "TinyASR"
    case "omni": "Omnilingual ASR"
    default: engine
    }
  }

  private func size(of plan: VoxPlan) -> String {
    guard plan.downloadBytes > 0 else { return "Download size unknown" }
    return ByteCountFormatter.string(fromByteCount: plan.downloadBytes, countStyle: .file)
      + " download"
  }
}
