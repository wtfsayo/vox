inductive Outcome where
  | unchanged | missing | downloaded
  deriving DecidableEq, Repr

open Outcome

-- A successful download publishes one validated asset. The last input is
-- its presence after taking the exclusive lock, not the initial plan.
def ensure (cached offline locked : Bool) : Outcome :=
  if cached then unchanged
  else if offline then missing
  else if locked then unchanged
  else downloaded

theorem onlineMiss : ensure false false false = downloaded := by decide

theorem offlineNoWrite (cached locked : Bool) :
    ensure cached true locked ≠ downloaded := by
  cases cached <;> cases locked <;> decide

theorem oneWriter (cached locked : Bool) :
    ensure cached false locked = downloaded ↔ cached = false ∧ locked = false := by
  cases cached <;> cases locked <;> decide

theorem reuseAfterPublish (cached offline : Bool) :
    ensure cached offline true ≠ downloaded := by
  cases cached <;> cases offline <;> decide

theorem stalePlanWouldMisreport :
    (if false then unchanged else downloaded) ≠ ensure false false true := by decide

#print axioms onlineMiss
#print axioms offlineNoWrite
#print axioms oneWriter
#print axioms reuseAfterPublish
#print axioms stalePlanWouldMisreport

inductive Transfer where
  | append | replace | restart | reject
  deriving DecidableEq, Repr

def transfer (partialFile : Bool) (status : Nat) (matchesRange : Bool) : Transfer :=
  if partialFile && status == 206 then
    if matchesRange then .append else .restart
  else if status == 200 then .replace
  else .reject

theorem appendIff (partialFile : Bool) (status : Nat) (matchesRange : Bool) :
    transfer partialFile status matchesRange = .append ↔
    partialFile = true ∧ status = 206 ∧ matchesRange = true := by
  by_cases h : status = 206 <;> cases partialFile <;> cases matchesRange <;>
    simp [transfer, h] <;> split <;> decide

theorem fullResponseReplaces (partialFile matchesRange : Bool) :
    transfer partialFile 200 matchesRange = .replace := by
  cases partialFile <;> cases matchesRange <;> decide

theorem matchedResume : transfer true 206 true = .append := by decide

#print axioms matchedResume
#print axioms appendIff
#print axioms fullResponseReplaces

def main : IO Unit := do
  for cached in [false, true] do
    for offline in [false, true] do
      for locked in [false, true] do
        let result := match ensure cached offline locked with
          | unchanged => "unchanged"
          | missing => "missing"
          | downloaded => "downloaded"
        IO.println s!"{cached} {offline} {locked} {result}"
  for partialFile in [false, true] do
    for status in [200, 206, 204] do
      for matchesRange in [false, true] do
        let action := match transfer partialFile status matchesRange with
          | .append => "append"
          | .replace => "replace"
          | .restart => "restart"
          | .reject => "reject"
        IO.println s!"{partialFile} {status} {matchesRange} {action}"
