import Foundation

enum Safety {
  static func canReplace(temporary: Bool, delivered: Bool, pending: Bool) -> Bool {
    !temporary || (delivered && !pending)
  }

  static func canPresentResult(current: Bool, idle: Bool, closed: Bool) -> Bool {
    current && idle && !closed
  }

  static func canStart(visible: Bool, approved: Bool, sameDevices: Bool, idle: Bool) -> Bool {
    visible && approved && sameDevices && idle
  }

  // A retry keeps the entry ID but gets a new operation UUID.
  static func canPublish(current: UUID?, completed: UUID, exists: Bool, cancelled: Bool) -> Bool {
    current == completed && exists && !cancelled
  }

  static func hasTranscript(ready: Bool, retained: Bool, hasText: Bool, hasPrevious: Bool) -> Bool {
    ready || retained || hasText || hasPrevious
  }

  static func pinLibraryRow(temporary: Bool, selected: Bool, included: Bool, attention: Bool)
    -> Bool
  {
    !temporary && selected && (included || attention)
  }

  static func canReviewLast(available: Bool, idle: Bool) -> Bool {
    available && idle
  }

  static func canCopy(ready: Bool, hasText: Bool, capturing: Bool) -> Bool {
    ready && hasText && !capturing
  }
}
