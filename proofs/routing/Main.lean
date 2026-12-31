inductive Mode where
  | fast | quality
  deriving DecidableEq

inductive Pick where
  | tinyasr | parakeet | original
  deriving DecidableEq

def choose (mode : Mode) (tiny parakeet : Bool) : Pick :=
  match mode with
  | .fast => if tiny then .tinyasr else .original
  | .quality => if parakeet then .parakeet else .original

theorem fastUsesPack (p : Bool) : choose .fast true p = .tinyasr := by rfl
theorem qualityUsesParakeet (t : Bool) : choose .quality t true = .parakeet := by rfl
theorem preserveDefault (m : Mode) (t p : Bool) :
    choose m t p = .original ↔ (if m = .fast then t else p) = false := by
  cases m <;> cases t <;> cases p <;> decide

theorem bothAvailable : choose .fast true true ≠ choose .quality true true := by decide

#print axioms fastUsesPack
#print axioms qualityUsesParakeet
#print axioms preserveDefault
#print axioms bothAvailable

def eligible (usable cached offline fits : Bool) : Bool :=
  usable && (cached || (!offline && fits))

theorem offlineIff (u c f : Bool) : eligible u c true f = (u && c) := by
  cases u <;> cases c <;> cases f <;> decide

theorem rejectsUnavailable (c o f : Bool) : eligible false c o f = false := by rfl

theorem downloadsFit (u o f : Bool) :
    eligible u false o f = true ↔ u = true ∧ o = false ∧ f = true := by
  cases u <;> cases o <;> cases f <;> decide

theorem cachedWithoutSpace : eligible true true true false = true := by decide

#print axioms offlineIff
#print axioms rejectsUnavailable
#print axioms downloadsFit
#print axioms cachedWithoutSpace

def main : IO Unit := do
  for m in [Mode.fast, Mode.quality] do
    for t in [false, true] do
      for p in [false, true] do
        let mode := if m = .fast then "fast" else "quality"
        let pick := match choose m t p with
          | .tinyasr => "tinyasr"
          | .parakeet => "parakeet"
          | .original => "original"
        IO.println s!"{mode} {t} {p} {pick}"
  for u in [false, true] do
    for c in [false, true] do
      for o in [false, true] do
        for f in [false, true] do
          IO.println s!"eligible {u} {c} {o} {f} {eligible u c o f}"
