import Accessibility
import AppKit
import SwiftUI

struct RootView: View {
  @ObservedObject var model: AppModel
  let navigate: () -> Void
  @State private var targeted = false
  @State private var showingJobs = false
  @State private var wide = false
  @State private var focusSearch = false
  @State private var unavailable: Set<URL> = []
  @State private var refresh = 0
  var motion = VoxMotion()

  var body: some View {
    let split = wide && !model.sidebarHidden
    let reviewing = model.page == .library && (model.selectedID != nil || model.reviewingBatch)
    let browsing = model.page == .library && !reviewing
    let showRecovery = !split && !browsing && !model.recoveries.isEmpty
    let results = LibraryResults(
      entries: split || browsing ? model.library.entries : [], filter: model.libraryFilter,
      query: model.libraryQuery, selectedID: reviewing ? model.selectedID : nil,
      unavailable: unavailable)

    NavigationSplitView(columnVisibility: visibility) {
      LibrarySourceList(
        model: model, sidebar: true, results: results, unavailable: unavailable,
        focusSearch: split ? $focusSearch : .constant(false)
      )
      .frame(minWidth: 248, idealWidth: 284, maxWidth: 340)
      .navigationSplitViewColumnWidth(min: 248, ideal: 284, max: 340)
      .toolbar(removing: wide ? nil : .sidebarToggle)
    } detail: {
      VStack(spacing: 0) {
        if model.phase != .idle && model.page == .library {
          HStack(spacing: 12) {
            CaptureActions(model: model)
            if split {
              Button("Return to recorder", action: model.showRecorder).voxSecondary()
                .help("Recorder (⌘1)")
            }
          }
          .padding(.horizontal, 20).padding(.vertical, 10)
          Divider()
        }
        if model.problem != nil || model.library.problem != nil || showRecovery {
          ViewThatFits(in: .vertical) {
            VStack(spacing: 8) { notices(showRecovery: showRecovery) }
              .fixedSize(horizontal: false, vertical: true)
            ScrollView { VStack(spacing: 8) { notices(showRecovery: showRecovery) } }
          }
          .frame(maxHeight: 112)
          .padding(.horizontal, 16)
        }
        if browsing && split {
          LibraryOverview(model: model, results: results, unavailable: unavailable)
        } else if browsing {
          LibrarySourceList(
            model: model, sidebar: false, results: results, unavailable: unavailable,
            focusSearch: $focusSearch)
        } else {
          LibraryView(model: model, split: split)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        activity(sidebarVisible: split)
      }
      .toolbar { workspaceToolbar(split: split, reviewing: reviewing) }
    }
    .navigationSplitViewStyle(.balanced)
    .onGeometryChange(for: Bool.self) {
      $0.size.width >= LibraryView.splitWidth
    } action: {
      wide = $0
    }
    .onReceive(model.focusLibrarySearch) { focusSearch = true }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in refresh += 1 }
    .onChange(of: model.libraryFilter) { _, filter in
      if filter == .attention { refresh += 1 }
    }
    .task(id: [model.library.audioRevision, refresh]) {
      let missing = await Self.missingAudio(in: model.library.entries)
      if !Task.isCancelled { unavailable = missing }
    }
    .overlay {
      if targeted {
        RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3)
          .padding(4).allowsHitTesting(false)
      }
    }
    .dropDestination(for: URL.self) { urls, _ in
      guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
      model.addFiles(urls)
      return true
    } isTargeted: {
      targeted = $0
    }
    .onChange(of: model.lastDictation?.state) { _, state in
      if let state { AccessibilityNotification.Announcement(state.displayName).post() }
    }
    .onChange(
      of: model.problem ?? model.library.problem ?? model.setupProblem ?? model.catalogProblem
    ) { _, problem in
      if let problem { AccessibilityNotification.Announcement(problem).post() }
    }
  }

  private nonisolated static func missingAudio(in entries: [LibraryEntry]) async -> Set<URL> {
    var result: Set<URL> = []
    for entry in entries where !entry.temporary {
      if Task.isCancelled { break }
      if let url = entry.audio, !Library.readable(url) { result.insert(url) }
    }
    return result
  }

  private var visibility: Binding<NavigationSplitViewVisibility> {
    Binding {
      wide && !model.sidebarHidden ? .all : .detailOnly
    } set: { visibility in
      guard wide else { return }
      let hidden = visibility == .detailOnly
      guard model.sidebarHidden != hidden else { return }
      model.sidebarHidden = hidden
      if hidden && model.page == .library && model.selectedID == nil && !model.reviewingBatch {
        model.showRecorder()
      }
    }
  }

  @ToolbarContentBuilder
  private func workspaceToolbar(split: Bool, reviewing: Bool) -> some ToolbarContent {
    let library = model.page == .library
    let capturing = !library && model.phase != .idle
    let lastResult =
      model.phase == .idle && model.page == .dictation
      && !model.showingNewRecording && model.lastDictation != nil
    let entryReview = lastResult || (reviewing && !model.reviewingBatch)
    ToolbarItemGroup(placement: .navigation) {
      if !split && !library {
        Button("Library", systemImage: "clock.arrow.circlepath", action: navigate)
          .help("Open Library (⌘2)")
      } else if !split && reviewing {
        Button("Back to Library", systemImage: "chevron.backward", action: navigate)
          .help("Back to Library (⌘[)")
      } else if !split && library && model.phase != .idle {
        Button("Recorder", systemImage: "mic", action: model.showRecorder)
          .help("Recorder (⌘1)")
      }
      if model.phase == .idle && (library || lastResult) {
        Button("New recording", systemImage: "plus", action: model.newRecording)
          .help("New recording (⌘N)")
      }
    }
    #if compiler(>=6.2)
      if #available(macOS 26, *) {
        ToolbarSpacer(.flexible, placement: .primaryAction)
      } else {
        ToolbarItem(placement: .principal) { Spacer() }
      }
    #else
      ToolbarItem(placement: .principal) { Spacer() }
    #endif
    ToolbarItemGroup(placement: .primaryAction) {
      if capturing {
        Button("Show floating recorder", systemImage: "pip") { _ = model.presentRecorder?() }
          .help("Show floating recorder (⌘3)")
      } else if !entryReview {
        TranscribeFilesButton(model: model)
        QuickSettingsButton(model: model)
      }
    }
  }

  @ViewBuilder private func notices(showRecovery: Bool) -> some View {
    if let problem = model.problem { ProblemNotice(message: problem) { model.problem = nil } }
    if let problem = model.library.problem {
      ProblemNotice(message: problem) { model.library.problem = nil }
    }
    if showRecovery {
      HStack {
        Label(
          "Interrupted recordings: \(model.recoveries.count)",
          systemImage: "waveform.badge.exclamationmark")
        Spacer()
        Button("Review", action: model.showAttention).voxSecondary()
      }
      .padding(.horizontal, 16)
      .frame(minHeight: 48)
      .voxSurface()
    }
  }

  @ViewBuilder private func activity(sidebarVisible: Bool) -> some View {
    let displayedID: UUID? =
      switch model.page {
      case .library: model.selectedID
      case .dictation where model.phase == .idle && !model.showingNewRecording:
        model.lastDictation?.id
      default: nil
      }
    let jobs = model.library.entries.reversed().filter {
      $0.id != displayedID && ($0.state == .queued || $0.state == .processing)
    }
    .sorted { $0.state == .processing && $1.state != .processing }
    let pending = !model.pendingFiles.isEmpty && model.page != .library && !sidebarVisible
    let busy = model.page == .library && model.reviewingBatch ? nil : model.busy
    if busy != nil || pending || !jobs.isEmpty {
      HStack(spacing: 10) {
        if let busy {
          ProgressView().controlSize(.small)
          Text(busy).lineLimit(2).help(busy)
        }
        if pending {
          Button("Review files (\(model.pendingFiles.count))", action: model.reviewFiles)
            .buttonStyle(.link)
        }
        if busy != nil && model.canCancelWork {
          Button("Cancel", action: model.cancelWork).voxSecondary()
        }
        Spacer(minLength: 0)
        if !jobs.isEmpty {
          Button("Activity (\(jobs.count))") { showingJobs = true }
            .voxSecondary()
            .popover(isPresented: $showingJobs) {
              ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                  ForEach(jobs) { job in
                    HStack {
                      VStack(alignment: .leading, spacing: 4) {
                        Button(job.title) {
                          showingJobs = false
                          if job.temporary { model.showLast() } else { model.openLibrary(job.id) }
                        }
                        .buttonStyle(.link).lineLimit(1).help(job.title)
                        .disabled(job.temporary && !model.canReviewLast)
                        Text(job.state.displayName).foregroundStyle(.secondary)
                      }
                      Spacer()
                      Button("Cancel") { model.library.cancel(job.id) }.voxSecondary()
                    }
                    .transition(.opacity)
                  }
                }
                .animation(motion.rows, value: jobs.map(\.id))
                .padding(16)
              }.frame(width: 320, height: min(320, CGFloat(jobs.count) * 56 + 28))
            }
        }
      }
      .padding(.horizontal, 16)
      .frame(minHeight: 52)
      .background(.regularMaterial)
    }
  }
}

struct TranscribeFilesButton: View {
  let model: AppModel

  var body: some View {
    Button("Transcribe files…", systemImage: "tray.and.arrow.down", action: model.chooseFiles)
      .help("Transcribe audio or video (⌘O)")
  }
}

private struct QuickSettingsButton: View {
  let model: AppModel
  @State private var showing = false

  var body: some View {
    Button("Quick settings", systemImage: "slider.horizontal.3") { showing.toggle() }
      .help("Quick settings")
      .popover(isPresented: $showing) { QuickSettingsView(model: model) }
  }
}

private struct ProblemNotice: View {
  let message: String
  let dismiss: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        .accessibilityHidden(true)
      Text(message)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
      Button(action: dismiss) {
        Label("Dismiss message", systemImage: "xmark")
          .labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .buttonStyle(.plain).help("Dismiss message")
    }
    .padding(.leading, 14)
    .padding(.vertical, 4)
    .padding(.trailing, 4)
    .voxSurface()
  }
}

struct TranscriptionSetup: View {
  @ObservedObject var model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if model.plan?.cached == false {
        Text(
          model.alternative?.cached == true
            ? "Use a model already on this Mac or download the selected one."
            : "Download this model once to transcribe offline."
        )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      TranscriptionOptions(model: model)
      ModelStatus(model: model)
    }
  }
}
