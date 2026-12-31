def canReplace (temporary delivered pending : Bool) : Bool :=
  !temporary || (delivered && !pending)

theorem temporaryProtected (d p : Bool) :
    canReplace true d p = true ↔ d = true ∧ p = false := by
  cases d <;> cases p <;> decide

theorem durableIndependent (d p : Bool) : canReplace false d p = true := by
  simp [canReplace]

def canPresentResult (current idle closed : Bool) : Bool :=
  current && idle && !closed

theorem resultOwnership (c i x : Bool) :
    canPresentResult c i x = true ↔ c = true ∧ i = true ∧ x = false := by
  cases c <;> cases i <;> cases x <;> decide

#print axioms temporaryProtected
#print axioms durableIndependent
#print axioms resultOwnership

def canReviewLast (available idle : Bool) := available && idle

def hasTranscript (ready retained text previous : Bool) :=
  ready || retained || text || previous

theorem reviewRequiresIdle (a i : Bool) :
    canReviewLast a i = true ↔ a = true ∧ i = true := by
  cases a <;> cases i <;> decide

theorem retainedEditor (ready text previous : Bool) :
    hasTranscript ready true text previous = true := by
  simp [hasTranscript]

theorem oldReviewDuringCapture (available : Bool) (h : available = true) :
    available = true ∧ canReviewLast available false = false := by
  simp [canReviewLast, h]

theorem oldClearedDraft :
    (false || false) = false ∧ hasTranscript false true false false = true := by decide

#print axioms reviewRequiresIdle
#print axioms retainedEditor
#print axioms oldReviewDuringCapture
#print axioms oldClearedDraft

def canStart (visible approved sameDevices idle : Bool) : Bool :=
  visible && approved && sameDevices && idle

theorem captureAuthorized (v a d i : Bool) :
    canStart v a d i = true ↔ v = true ∧ a = true ∧ d = true ∧ i = true := by
  cases v <;> cases a <;> cases d <;> cases i <;> decide

-- Only equality is observable on operation UUIDs.
def canPublish {Nonce : Type} [DecidableEq Nonce] (current : Option Nonce)
    (completed : Nonce) (present cancelled : Bool) : Bool :=
  decide (current = some completed) && present && !cancelled

theorem publicationAuthorized {Nonce : Type} [DecidableEq Nonce] (current : Option Nonce)
    (completed : Nonce) (present cancelled : Bool) :
    canPublish current completed present cancelled = true ↔
      current = some completed ∧ present = true ∧ cancelled = false := by
  simp [canPublish, and_assoc]

theorem rejectsStale {Nonce : Type} [DecidableEq Nonce] (current : Option Nonce)
    (completed : Nonce) (present cancelled : Bool) (stale : current ≠ some completed) :
    canPublish current completed present cancelled = false := by
  simp [canPublish, stale]

def canCopy (ready hasText capturing : Bool) : Bool :=
  ready && hasText && !capturing

theorem copyReady (r t c : Bool) :
    canCopy r t c = true ↔ r = true ∧ t = true ∧ c = false := by
  cases r <;> cases t <;> cases c <;> decide

theorem allowedCases :
    canReplace true true false = true ∧
    canPresentResult true true false = true ∧
    canStart true true true true = true ∧
    canPublish (some 0) 0 true false = true ∧
    canCopy true true false = true := by decide

theorem staleCase :
    some 1 ≠ some 0 ∧ canPublish (some 1) 0 true false = false := by decide

#print axioms captureAuthorized
#print axioms publicationAuthorized
#print axioms rejectsStale
#print axioms copyReady
#print axioms allowedCases
#print axioms staleCase

def shouldMigrate (legacyExists imported : Bool) : Bool :=
  legacyExists && !imported

def shouldMirror (enabled temporary ready : Bool) : Bool :=
  enabled && !temporary && ready

-- The remote date is compared to the local date; none means no local date.
def acceptRemote (localPending : Bool) (remoteOrder : Option Ordering) : Bool :=
  if localPending then false
  else match remoteOrder with
    | none => true
    | some order => order == .gt

theorem migrationEligible (e i : Bool) :
    shouldMigrate e i = true ↔ e = true ∧ i = false := by
  cases e <;> cases i <;> decide

theorem mirrorEligible (e t r : Bool) :
    shouldMirror e t r = true ↔ e = true ∧ t = false ∧ r = true := by
  cases e <;> cases t <;> cases r <;> decide

theorem remoteEligible (p : Bool) (o : Option Ordering) :
    acceptRemote p o = true ↔ p = false ∧ (o = none ∨ o = some .gt) := by
  cases o with
  | none => cases p <;> decide
  | some order => cases order <;> cases p <;> decide

theorem storageAllowedCases :
    shouldMigrate true false = true ∧
    shouldMirror true false true = true ∧
    acceptRemote false none = true ∧
    acceptRemote false (some .gt) = true := by decide

#print axioms migrationEligible
#print axioms mirrorEligible
#print axioms remoteEligible
#print axioms storageAllowedCases

def pinLibraryRow (temporary selected included attention : Bool) :=
  !temporary && selected && (included || attention)

theorem pinOnlySelectedSaved (t s i a : Bool) :
    pinLibraryRow t s i a = true ↔ t = false ∧ s = true ∧ (i = true ∨ a = true) := by
  cases t <;> cases s <;> cases i <;> cases a <;> decide

theorem retryWasHidden :
    (false && (true || false)) = false ∧ pinLibraryRow false true false true = true := by decide

#print axioms pinOnlySelectedSaved
#print axioms retryWasHidden

def main : IO Unit := do
  for a in [false, true] do
    for b in [false, true] do
      IO.println s!"review {a} {b} {canReviewLast a b}"
      for c in [false, true] do
        for d in [false, true] do
          IO.println s!"editor {a} {b} {c} {d} {hasTranscript a b c d}"
          IO.println s!"pin {a} {b} {c} {d} {pinLibraryRow a b c d}"
  for t in [false, true] do
    for d in [false, true] do
      for p in [false, true] do
        IO.println s!"replace {t} {d} {p} {canReplace t d p}"
        IO.println s!"present {t} {d} {p} {canPresentResult t d p}"
  for v in [false, true] do
    for a in [false, true] do
      for d in [false, true] do
        for i in [false, true] do
          IO.println s!"start {v} {a} {d} {i} {canStart v a d i}"
  for current in [none, some 0, some 1] do
    let state := match current with
      | none => "missing"
      | some 0 => "matching"
      | some _ => "replaced"
    for p in [false, true] do
      for c in [false, true] do
        IO.println s!"publish {state} {p} {c} {canPublish current 0 p c}"
  for r in [false, true] do
    for t in [false, true] do
      for c in [false, true] do
        IO.println s!"copy {r} {t} {c} {canCopy r t c}"
  for e in [false, true] do
    for i in [false, true] do
      IO.println s!"migrate {e} {i} {shouldMigrate e i}"
  for e in [false, true] do
    for t in [false, true] do
      for r in [false, true] do
        IO.println s!"mirror {e} {t} {r} {shouldMirror e t r}"
  for p in [false, true] do
    for o in [none, some Ordering.lt, some .eq, some .gt] do
      let state := match o with
        | none => "missing"
        | some .lt => "older"
        | some .eq => "equal"
        | some .gt => "newer"
      IO.println s!"remote {p} {state} {acceptRemote p o}"
