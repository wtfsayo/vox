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
