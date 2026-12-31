import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LibraryBatch: View {
  @ObservedObject var model: AppModel
  @State private var showingOptions = false
  var motion = VoxMotion()

  var body: some View {
    let files = model.pendingFiles
    if !files.isEmpty {
      GeometryReader { area in
        let compact = area.size.height < 500
        let spacing: CGFloat = compact ? 8 : 16
        let rows = fileRows(files)
        VStack(spacing: spacing) {
          ViewThatFits(in: .vertical) {
            VStack(spacing: spacing) {
              ScrollView { rows }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: 60, idealHeight: 60, maxHeight: CGFloat(files.count) * 61)
                .accessibilityLabel("Files to transcribe")
              controls(count: files.count)
            }
            // Recording controls and notices can leave room for just one row.
            ScrollView {
              VStack(spacing: spacing) {
                rows
                controls(count: files.count)
              }
            }
            .accessibilityLabel("Files to transcribe")
          }
          footer(count: files.count, compact: compact)
            .layoutPriority(1)
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, area.size.width < 460 ? 20 : 28)
        .padding(.vertical, compact ? 8 : 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  private func controls(count: Int) -> some View {
    VStack(spacing: 8) {
      HStack {
        Button("Add files…", systemImage: "plus", action: model.chooseFiles)
          .voxSecondary()
          .help("Add files to this batch (⌘O)")
        Spacer()
        if count > 1 {
          Button("Clear all", action: model.clearPendingFiles)
            .buttonStyle(.borderless)
            .help("Remove all files from this batch")
        }
      }
      Divider()
      if model.catalogProblem != nil {
        TranscriptionOptions(model: model, review: true)
      } else {
        options
      }
      if model.plan?.cached == true, model.plan?.note != nil || model.setupProblem != nil {
        ModelStatus(model: model, review: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private var options: some View {
    let language = model.languages.first { $0.code == model.language }?.name ?? model.language
    let automatic = model.language == "auto"
    let mode = model.mode.rawValue.capitalized
    return Button {
      showingOptions = true
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "globe")
        Text(language).lineLimit(1)
        if !automatic {
          Text("·")
          Text(mode).fixedSize()
        }
        Image(systemName: "chevron.down").font(.caption.weight(.semibold))
      }
      .font(.body.weight(.medium))
      .frame(minHeight: 32)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Language and mode")
    .accessibilityValue(automatic ? language : "\(language), \(mode)")
    .help(automatic ? "Choose a language to change mode." : "Change language and mode")
    .disabled(model.phase != .idle || model.busy != nil)
    .popover(isPresented: $showingOptions) {
      TranscriptionOptions(model: model, review: true)
        .frame(width: 296)
        .padding(12)
    }
  }

  @ViewBuilder private func footer(count: Int, compact: Bool) -> some View {
    if let busy = model.busy {
      HStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text(busy)
        Spacer(minLength: 0)
        if model.canCancelWork {
          Button("Cancel", action: model.cancelWork).voxSecondary()
        }
      }
    } else if model.plan?.cached == true {
      VStack(spacing: compact ? 8 : 12) {
        Button {
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) { model.transcribePendingFiles() }
        } label: {
          HStack(spacing: 10) {
            Image(systemName: "waveform").accessibilityHidden(true)
            Text(count == 1 ? "Transcribe" : "Transcribe \(count) files")
          }
        }
        .voxAction(primary: true, height: compact ? 44 : 56)
        .keyboardShortcut(.defaultAction)
        Text("On-device transcription. Originals stay unchanged.")
          .font(.body)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .fixedSize(horizontal: false, vertical: true)
    } else if model.plan == nil {
      if model.setupProblem == nil || model.setupProblem != model.catalogProblem {
        HStack(spacing: 12) {
          let message = Text(model.setupProblem ?? "No speech model is selected.")
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
          ViewThatFits(in: .vertical) {
            message
            ScrollView { message }
          }
          .frame(maxWidth: .infinity, maxHeight: 64, alignment: .leading)
          Button("Check again", action: model.retryModelCheck)
            .voxSecondary()
            .fixedSize()
            .disabled(model.phase != .idle)
        }
      }
    } else {
      ModelStatus(model: model, review: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func fileRows(_ files: [URL]) -> some View {
    let index = fileIndex(files)
    return LazyVStack(spacing: 0) {
      ForEach(files, id: \.self) { url in
        if url != files.first {
          Divider().padding(.leading, 44)
        }
        MediaFileRow(url: url, folder: folder(for: url, in: index), single: files.count == 1) {
          model.removePendingFile(url)
        }
        .transition(.opacity)
      }
    }
    .animation(motion.rows, value: files)
  }

  private func fileIndex(_ files: [URL]) -> (names: [String: Int], parents: [String: [String: Int]])
  {
    var names: [String: Int] = [:]
    var parents: [String: [String: Int]] = [:]
    for url in files {
      let base = url.lastPathComponent
      names[base, default: 0] += 1
      parents[base, default: [:]][url.deletingLastPathComponent().lastPathComponent, default: 0] +=
        1
    }
    return (names, parents)
  }

  // Duplicated names show the immediate parent when that parent is unique for the
  // basename; identical parent names fall back to the full path.
  private func folder(
    for url: URL, in index: (names: [String: Int], parents: [String: [String: Int]])
  ) -> String? {
    let base = url.lastPathComponent
    guard index.names[base] != 1 else { return nil }
    let parent = url.deletingLastPathComponent()
    return index.parents[base]?[parent.lastPathComponent] == 1
      ? parent.lastPathComponent
      : parent.path(percentEncoded: false)
  }
}

private enum MediaInfo {
  static func load(_ url: URL) async -> String {
    guard !Task.isCancelled else { return "" }
    let size = await fileSize(of: url)
    guard !Task.isCancelled else { return "" }
    var parts: [String] = []
    if let type = UTType(filenameExtension: url.pathExtension.lowercased()),
      type.conforms(to: .audiovisualContent)
    {
      let asset = AVURLAsset(url: url)
      if let seconds = (try? await asset.load(.duration))?.seconds,
        seconds.isFinite, seconds > 0
      {
        parts.append(playbackTime(seconds))
      }
    }
    if let size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
    return parts.joined(separator: " · ")
  }

  private nonisolated static func fileSize(of url: URL) async -> Int64? {
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
    return Int64(size)
  }
}

private struct MediaFileRow: View {
  let url: URL
  let folder: String?
  let single: Bool
  let remove: () -> Void
  @State private var metadata = ""
  @State private var hoveringRemove = false
  @FocusState private var removeFocused: Bool

  private var parent: String {
    url.deletingLastPathComponent().path(percentEncoded: false)
  }

  private var symbol: String {
    guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
      return "doc.text"
    }
    if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
    if type.conforms(to: .audio) { return "waveform" }
    return "doc.text"
  }

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: symbol)
        .font(.system(size: 22, weight: .medium))
        .foregroundStyle(Color.voxCoral)
        .frame(width: 32)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(url.lastPathComponent)
          .font(single ? .title.weight(.semibold) : .title3.weight(.semibold))
          .lineLimit(1)
          .truncationMode(.middle)
          .accessibilityAddTraits(.isHeader)
        if folder != nil || !metadata.isEmpty {
          HStack(spacing: 0) {
            if let folder {
              Text(folder).lineLimit(1).truncationMode(.middle)
              if !metadata.isEmpty {
                Text(" · ").fixedSize()
                Text(metadata).fixedSize(horizontal: true, vertical: false)
              }
            } else {
              Text(metadata)
            }
          }
          .font(.body)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }
      }
      .help(url.path(percentEncoded: false))
      Spacer(minLength: 0)
      Button(action: remove) {
        Image(systemName: "xmark")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 44, height: 44)
          .background(
            hoveringRemove || removeFocused ? Color.secondary.opacity(0.14) : Color.clear,
            in: Circle()
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .focused($removeFocused)
      .onHover { hoveringRemove = $0 }
      .accessibilityLabel("Remove \(url.lastPathComponent) from batch")
      .accessibilityHint(folder != nil ? parent : "")
      .help("Remove \(url.lastPathComponent) from batch")
    }
    .frame(minHeight: 60)
    .task(id: url) {
      let loaded = await MediaInfo.load(url)
      if !Task.isCancelled { metadata = loaded }
    }
  }
}

struct InterruptedAudio: View {
  @ObservedObject var model: AppModel
  let directory: URL
  @State private var date: Date?

  private var temporary: Bool {
    directory.deletingLastPathComponent().lastPathComponent == "Temporary"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(temporary ? "Interrupted dictation" : "Interrupted recording")
        .font(.body.weight(.medium))
      if let date {
        Text(date.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(.primary)
      }
      Text(
        temporary
          ? "Quitting deletes this temporary audio. Recover it first."
          : "Recover to save and transcribe this audio."
      )
      .font(.callout)
      .lineLimit(nil)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Recover") { model.recover(directory) }.voxSecondary()
          .disabled(model.phase != .idle || model.busy != nil)
        Spacer(minLength: 0)
        Menu {
          Button("Show in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([directory])
          }
          Divider()
          Button("Discard…", role: .destructive) { model.discard(directory) }
            .disabled(model.phase != .idle || model.busy != nil)
        } label: {
          Label("Recording actions", systemImage: "ellipsis.circle")
            .labelStyle(.iconOnly)
            .foregroundStyle(.primary)
            .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("Recording actions")
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(.vertical, 6)
    .task(id: directory) {
      date = try? directory.resourceValues(forKeys: [.creationDateKey]).creationDate
    }
  }
}
