import Foundation

@main
struct DesktopPolicyLink {
  static func main() {
    let flags = [false, true]
    for a in flags {
      for b in flags {
        check("review \(a) \(b) \(Safety.canReviewLast(available: a, idle: b))")
        for c in flags {
          for d in flags {
            let editor = Safety.hasTranscript(ready: a, retained: b, hasText: c, hasPrevious: d)
            check("editor \(a) \(b) \(c) \(d) \(editor)")
            let pin = Safety.pinLibraryRow(temporary: a, selected: b, included: c, attention: d)
            check("pin \(a) \(b) \(c) \(d) \(pin)")
          }
        }
      }
    }
    for a in flags {
      for b in flags {
        for c in flags {
          let replace = Safety.canReplace(temporary: a, delivered: b, pending: c)
          let present = Safety.canPresentResult(current: a, idle: b, closed: c)
          check("replace \(a) \(b) \(c) \(replace)")
          check("present \(a) \(b) \(c) \(present)")
        }
      }
    }
    for visible in flags {
      for approved in flags {
        for sameDevices in flags {
          for idle in flags {
            let actual = Safety.canStart(
              visible: visible, approved: approved, sameDevices: sameDevices, idle: idle
            )
            check("start \(visible) \(approved) \(sameDevices) \(idle) \(actual)")
          }
        }
      }
    }

    let completed = UUID(uuidString: "00000000-0000-4000-8000-000000000000")!
    let replacement = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    let states: [(String, UUID?)] = [
      ("missing", nil), ("matching", completed), ("replaced", replacement),
    ]
    for (state, current) in states {
      for exists in flags {
        for cancelled in flags {
          let actual = Safety.canPublish(
            current: current, completed: completed, exists: exists, cancelled: cancelled
          )
          check("publish \(state) \(exists) \(cancelled) \(actual)")
        }
      }
    }

    for ready in flags {
      for hasText in flags {
        for capturing in flags {
          let actual = Safety.canCopy(ready: ready, hasText: hasText, capturing: capturing)
          check("copy \(ready) \(hasText) \(capturing) \(actual)")
        }
      }
    }

    for legacyExists in flags {
      for imported in flags {
        let actual = StoragePolicy.shouldMigrate(legacyExists: legacyExists, imported: imported)
        check("migrate \(legacyExists) \(imported) \(actual)")
      }
    }
    for enabled in flags {
      for temporary in flags {
        for ready in flags {
          let actual = StoragePolicy.shouldMirror(enabled: enabled, temporary: temporary, ready: ready)
          check("mirror \(enabled) \(temporary) \(ready) \(actual)")
        }
      }
    }

    let remote = Date(timeIntervalSinceReferenceDate: 0)
    let dates: [(String, Date?)] = [
      ("missing", nil), ("older", remote.addingTimeInterval(1)),
      ("equal", remote), ("newer", remote.addingTimeInterval(-1)),
    ]
    for pending in flags {
      for (state, local) in dates {
        let actual = StoragePolicy.acceptRemote(
          localPending: pending, localModified: local, remoteModified: remote
        )
        check("remote \(pending) \(state) \(actual)")
      }
    }
    if let extra = readLine() {
      fail("Unexpected Lean row: \(extra)")
    }
    print("Swift matches Lean: 4 review, 16 editor, 16 pin, 8 replacement, 8 presentation, 16 capture, 12 publication, 8 copy, 4 migration, 8 mirror and 8 remote cases.")
  }

  private static func check(_ actual: String) {
    let expected = readLine()
    if expected != actual {
      fail("Lean: \(expected ?? "end of input")\nSwift: \(actual)")
    }
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
  }
}
