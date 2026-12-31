import AppKit
import SwiftUI

// IME composition can still be marked when the user clicks Copy or Export.
// Ordinary edits already reach Library synchronously through textDidChange.
@MainActor
final class TranscriptDraft {
  fileprivate weak var editor: NSTextView?

  func commit(_ edit: (String) -> Void) {
    guard let editor, editor.hasMarkedText() else { return }
    editor.unmarkText()
    edit(editor.string)
  }
}

struct TranscriptEditor: NSViewRepresentable {
  let text: String
  let label: String
  var onEdit: ((String) -> Void)?
  let onCopyFailure: () -> Void
  var draft: TranscriptDraft? = nil
  var fontSize: CGFloat = 16

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.drawsBackground = false
    let editor = LocalTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
    editor.minSize = .zero
    editor.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    editor.isVerticallyResizable = true
    editor.isHorizontallyResizable = false
    editor.autoresizingMask = [.width]
    editor.textContainer?.containerSize = NSSize(
      width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
    editor.textContainer?.widthTracksTextView = true
    editor.textContainer?.lineFragmentPadding = 0
    editor.textContainerInset = NSSize(width: 0, height: 4)
    editor.drawsBackground = false
    editor.textColor = .labelColor
    editor.insertionPointColor = .textColor
    editor.isRichText = false
    editor.importsGraphics = false
    editor.font = .systemFont(ofSize: fontSize)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = fontSize * 0.32
    paragraph.paragraphSpacing = fontSize * 0.4
    editor.defaultParagraphStyle = paragraph
    editor.typingAttributes[.paragraphStyle] = paragraph
    editor.isAutomaticTextReplacementEnabled = false
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.allowsUndo = true
    editor.string = text
    editor.delegate = context.coordinator
    scroll.documentView = editor
    return scroll
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let editor = scroll.documentView as? LocalTextView else { return }
    context.coordinator.onEdit = onEdit
    draft?.editor = editor
    editor.onCopyFailure = onCopyFailure
    editor.setAccessibilityLabel(label)
    if editor.isEditable != (onEdit != nil) {
      editor.isEditable = onEdit != nil
      editor.isSelectable = true
    }
    guard !editor.hasMarkedText(), editor.string != text else { return }
    let selection = editor.selectedRange()
    editor.string = text
    editor.undoManager?.removeAllActions()
    let length = (text as NSString).length
    let start = min(selection.location, length)
    editor.setSelectedRange(NSRange(location: start, length: min(selection.length, length - start)))
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var onEdit: ((String) -> Void)?

    func textDidChange(_ notification: Notification) {
      guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
      onEdit?(editor.string)
    }
  }
}

private final class LocalTextView: NSTextView {
  private let history = UndoManager()
  override var undoManager: UndoManager? { history }
  var onCopyFailure: (() -> Void)?

  // Handle Edit menu commands here before they reach the window's undo manager.
  @objc func undo(_ sender: Any?) {
    guard isEditable, history.canUndo else { return }
    breakUndoCoalescing()
    history.undo()
  }

  @objc func redo(_ sender: Any?) {
    guard isEditable, history.canRedo else { return }
    history.redo()
  }

  override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(undo(_:)): return isEditable && history.canUndo
    case #selector(redo(_:)): return isEditable && history.canRedo
    default: return super.validateMenuItem(menuItem)
    }
  }

  private func copySelection() -> Bool {
    let content = string as NSString
    let selected = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
    guard !selected.isEmpty else { return false }
    guard LocalClipboard.write(selected.map { content.substring(with: $0) }.joined(separator: "\n"))
    else {
      onCopyFailure?()
      return false
    }
    return true
  }

  override func copy(_ sender: Any?) { _ = copySelection() }

  override func cut(_ sender: Any?) {
    guard isEditable, copySelection() else { return }
    delete(sender)
  }

  override func insertTab(_ sender: Any?) { window?.selectNextKeyView(self) }
  override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(self) }
}
