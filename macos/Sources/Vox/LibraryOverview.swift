import SwiftUI

struct LibraryOverview: View {
  @ObservedObject var model: AppModel
  let results: LibraryResults
  let unavailable: Set<URL>

  private var searching: Bool { !model.libraryQuery.isEmpty }
  private var recent: Bool { !searching && model.libraryFilter == .all }
  private var showRecovery: Bool {
    !searching && (recent || model.libraryFilter == .attention) && !model.recoveries.isEmpty
  }
  private var showPending: Bool {
    !searching && (recent || model.libraryFilter == .files) && !model.pendingFiles.isEmpty
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        if !recent {
          ViewThatFits(in: .horizontal) {
            HStack {
              heading
              Spacer()
              clearControls
            }
            VStack(alignment: .leading, spacing: 8) {
              heading
              clearControls
            }
          }
          if searching {
            let scope = model.libraryFilter == .all ? "Library" : model.libraryFilter.title
            Text("\(scope) · “\(model.libraryQuery)”")
              .foregroundStyle(.secondary).lineLimit(2)
          }
        }
        if showRecovery {
          if recent { Text("Needs attention").voxTitle() }
          ForEach(model.recoveries, id: \.self) { directory in
            InterruptedAudio(model: model, directory: directory)
            Divider()
          }
        }
        if showPending {
          let count = model.pendingFiles.count
          HStack {
            Label(
              count == 1 ? "1 pending file" : "\(count.formatted()) pending files",
              systemImage: "tray.full"
            ).font(.headline)
            Spacer()
            Button("Review files", action: model.reviewFiles).voxSecondary()
          }
          Divider()
        }
        if results.count > 0 {
          if recent { Text("Recently saved").voxTitle() }
          let entries = results.visible.prefix(recent ? 3 : results.count)
          ForEach(entries) { entry in
            Button {
              model.selectedID = entry.id
            } label: {
              OverviewResult(
                entry: entry, query: model.libraryQuery,
                missing: entry.audio.map(unavailable.contains) == true)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open in Library")
            if entry.id != entries.last?.id { Divider() }
          }
        } else if !showRecovery && !showPending {
          emptyState
        }
      }
      .frame(maxWidth: 560)
      .padding(28)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    .id(model.libraryFilter)
    .id(model.libraryQuery)
  }

  private var heading: some View {
    Text(searching ? "Search results" : model.libraryFilter.title).voxTitle()
  }

  private var clearControls: some View {
    HStack {
      if searching {
        Button("Clear search") { model.libraryQuery = "" }.voxSecondary()
      }
      if model.libraryFilter != .all {
        Button("Clear filter") { model.libraryFilter = .all }.voxSecondary()
      }
    }
  }

  @ViewBuilder private var emptyState: some View {
    if searching {
      ContentUnavailableView(
        "No matches", systemImage: "magnifyingglass",
        description: Text("Try another title or phrase from the transcript."))
    } else {
      switch model.libraryFilter {
      case .all, .files:
        ContentUnavailableView {
          Label(recent ? "No saved items" : "No imported files", systemImage: "tray")
        } description: {
          Text("Drop audio or video here to transcribe it on this Mac.")
        } actions: {
          Button("Transcribe files…", action: model.chooseFiles).voxSecondary()
        }
      case .attention:
        ContentUnavailableView("Nothing needs attention", systemImage: "checkmark.circle")
      case .dictations:
        ContentUnavailableView(
          "No saved dictations", systemImage: "mic",
          description: Text(
            model.saveDictations
              ? "Your next saved dictation will appear here."
              : "Turn on “Save dictations in Library” in Settings to keep future dictations."))
      case .meetings:
        ContentUnavailableView(
          "No saved meetings", systemImage: "person.2",
          description: Text("Meetings appear here after you stop recording."))
      }
    }
  }
}

private struct OverviewResult: View {
  let entry: LibraryEntry
  let query: String
  let missing: Bool

  private var kind: LibraryFilter {
    switch entry.kind {
    case .dictation: .dictations
    case .meeting: .meetings
    case .file: .files
    }
  }

  private var status: String? {
    if entry.state != .ready { return entry.state.displayName }
    if missing { return "Audio unavailable" }
    if !entry.warnings.isEmpty { return "Audio warning" }
    return nil
  }

  private func excerpt(_ text: String) -> String? {
    guard let match = text.localizedStandardRange(of: query) else { return nil }
    let start =
      text.index(match.lowerBound, offsetBy: -28, limitedBy: text.startIndex)
      ?? text.startIndex
    let snippet = text[start...].prefix(180).split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    return start == text.startIndex ? snippet : "…\(snippet)"
  }

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: kind.symbol).frame(width: 20).foregroundStyle(.secondary)
        .accessibilityLabel(kind.title)
      VStack(alignment: .leading, spacing: 5) {
        let titleMatch = !query.isEmpty && entry.title.localizedStandardContains(query)
        Text(titleMatch ? entry.title : entry.displayTitle)
          .font(.title3.weight(.medium)).lineLimit(1)
          .truncationMode(entry.kind == .file ? .middle : .tail).help(entry.title)
        if !query.isEmpty && !titleMatch {
          if let snippet = excerpt(entry.text) {
            Text(snippet).lineLimit(2)
          } else if let snippet = entry.previousText.flatMap(excerpt) {
            Text("Previous text: \(snippet)").lineLimit(2)
          }
        }
        HStack {
          Text(entry.date.formatted(date: .abbreviated, time: .shortened))
          if let status {
            Text(status).foregroundStyle(.primary)
          }
        }
        .font(.callout).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.forward").foregroundStyle(.secondary).accessibilityHidden(true)
    }
    .padding(.vertical, 4)
    .contentShape(Rectangle())
  }
}
