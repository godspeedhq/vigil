/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# Reloading the configuration (SPECIFICATION.md §16.1, §16.3, §16.5)

At every tick the supervisor decides which configuration is in force:

* The local file is read again when it changed. An invalid one is rejected
  as a whole, and the last valid configuration stays in force (§16.3); at
  startup, it stops Vigil instead.
* A valid local file naming no source is in force, and is kept as
  `state/config.valid`, the copy a later rejected edit falls back to.
* A valid file naming sources (a pointer file, or a configuration with
  `config_source`) puts the supervisor in fetch mode. It then runs what the
  activation record names, once that copy is whole and valid (§16.5).
  Until then: the last valid local configuration, if no fetched one has
  ever been in force; otherwise nothing runs.

As app/lib/windows/Supervisor.ps1 does it (`$loadConfig`). Where
app/lib/posix/supervisor.sh (`_vigil_sup_config`) differed before 1.5.17,
it is written apart at the end (`stepBash`), with what the difference
allowed. Both differences are fixed in 1.5.17 (#349): bash now decides as
`step` does.

Validation is a pure function of the file's content (§16.3), so a
configuration is modelled as its content, `C`, and validation as any
`ok : C → Bool`. Whether a configuration names sources is any
`src : C → Bool`.
-/

namespace Vigil.Reload

/-- `start`: nothing loaded yet. -/
inductive Mode where
  | start
  | loc
  | fetch
  deriving DecidableEq

/-- What the activation record gives at this tick. -/
inductive Record (C : Type) where
  /-- None, or one that cannot be read. -/
  | absent
  /-- The stored copy it names is gone, or does not match its name. -/
  | damaged
  /-- The stored copy it names, whole. -/
  | stored (c : C)

structure State (C : Type) where
  mode : Mode
  /-- The local file last read (the digest each engine keeps). -/
  seen : Option C
  /-- In fetch mode, the last valid local file: its settings apply while
  nothing runs. -/
  pointer : Option C
  /-- `state/config.valid`. -/
  valid : Option C
  /-- `state/config.fetched`: a fetched configuration has been in force. -/
  fetched : Bool
  /-- The configuration whose settings are applied. -/
  inForce : Option C
  /-- Whether its jobs run (false while waiting for a fetch). -/
  jobs : Bool
  /-- `vigil.supervisor.config_reload_failed`. -/
  rejected : Bool

variable {C : Type} [DecidableEq C] (ok src : C → Bool)

/-- No usable activation record: the last valid local configuration, as long
as nothing fetched has been in force since it was made; otherwise nothing
runs, under the settings of the last valid local file. -/
def fallback (s : State C) : State C :=
  match s.valid with
  | some v =>
    if !s.fetched && ok v && !src v then { s with inForce := some v, jobs := true }
    else { s with inForce := s.pointer, jobs := false }
  | none => { s with inForce := s.pointer, jobs := false }

/-- Fetch mode: what the activation record names, when it is whole and
valid. -/
def fromRecord (s : State C) : Record C → State C
  | .absent => fallback ok src s
  | .damaged => fallback ok src s
  | .stored c =>
    if ok c then { s with inForce := some c, jobs := true, fetched := true }
    else fallback ok src s

/-- One tick. `file` is the local file as read and validated; `saved` is
what it holds when it is copied to `state/config.valid` a moment later (an
edit can be saved in between). `none`: Vigil stops. -/
def step (s : State C) (file saved : C) (rec : Record C) : Option (State C) :=
  if s.seen = some file ∧ s.mode ≠ .start then
    if s.mode = .fetch then some (fromRecord ok src s rec) else some s
  else if ok file = false then
    if s.mode = .start then none else some { s with seen := some file, rejected := true }
  else if src file = true then
    some (fromRecord ok src
      { s with seen := some file, rejected := false, mode := .fetch, pointer := some file } rec)
  else
    some { s with mode := .loc, rejected := false, fetched := false, inForce := some file,
                  jobs := true,
                  valid := if saved = file then some file else s.valid,
                  seen := if saved = file then some file else none }

/-- Everything the supervisor holds, or keeps to fall back to, passed
validation. -/
abbrev Good (s : State C) : Prop :=
  (∀ c, s.inForce = some c → ok c = true) ∧
  (∀ c, s.valid = some c → ok c = true) ∧
  (∀ c, s.pointer = some c → ok c = true)

theorem fallback_good (s : State C) (h : Good ok s) : Good ok (fallback ok src s) := by
  obtain ⟨hf, hv, hp⟩ := h
  unfold fallback
  split
  · rename_i v hvs
    split
    · refine ⟨?_, hv, hp⟩
      intro c hc
      simp at hc
      subst hc
      exact hv _ hvs
    · exact ⟨hp, hv, hp⟩
  · exact ⟨hp, hv, hp⟩

theorem fromRecord_good (s : State C) (rec : Record C) (h : Good ok s) :
    Good ok (fromRecord ok src s rec) := by
  cases rec with
  | absent => exact fallback_good ok src s h
  | damaged => exact fallback_good ok src s h
  | stored c =>
    by_cases hc : ok c = true
    · obtain ⟨_, hv, hp⟩ := h
      simp only [fromRecord, hc, if_true]
      refine ⟨?_, hv, hp⟩
      intro c' hc'
      simp at hc'
      subst hc'
      exact hc
    · simp only [fromRecord, hc]
      exact fallback_good ok src s h

/-- **C1. A rejected configuration is never in force, nor kept to fall back
to.** Whatever the files and records hold at each tick, everything the
supervisor holds passed validation. -/
theorem step_good (s : State C) (file saved : C) (rec : Record C) (h : Good ok s)
    (s' : State C) (hs : step ok src s file saved rec = some s') : Good ok s' := by
  unfold step at hs
  split at hs
  · split at hs
    · cases hs
      exact fromRecord_good ok src s rec h
    · cases hs
      exact h
  · split at hs
    · split at hs
      · cases hs
      · cases hs
        exact h
    · rename_i hgood
      have hok : ok file = true := by simpa using hgood
      split at hs
      · cases hs
        apply fromRecord_good
        obtain ⟨hf, hv, _⟩ := h
        refine ⟨hf, hv, ?_⟩
        intro c hc
        simp at hc
        subst hc
        exact hok
      · cases hs
        obtain ⟨_, hv, hp⟩ := h
        refine ⟨?_, ?_, hp⟩
        · intro c hc
          simp at hc
          subst hc
          exact hok
        · intro c hc
          dsimp only at hc
          split at hc
          · simp at hc
            subst hc
            exact hok
          · exact hv c hc

/-- **C2. A rejected edit changes nothing in force.** Once a configuration
has been loaded, an invalid file only marks the reload failed: what is in
force, whether its jobs run, and the copy to fall back to stay as they
were. -/
theorem rejected_keeps (s : State C) (file saved : C) (rec : Record C)
    (hm : s.mode ≠ .start) (hn : s.seen ≠ some file) (hbad : ok file = false) :
    step ok src s file saved rec = some { s with seen := some file, rejected := true } := by
  unfold step
  rw [if_neg (fun h => hn h.1), if_pos hbad, if_neg hm]

/-- **C3. At startup an invalid configuration stops Vigil.** -/
theorem startup_stops (s : State C) (file saved : C) (rec : Record C)
    (hm : s.mode = .start) (hbad : ok file = false) :
    step ok src s file saved rec = none := by
  unfold step
  rw [if_neg (fun h => h.2 hm), if_pos hbad, if_pos hm]

/-- **C4. Once a fetched configuration has been in force, jobs run only from
a whole, valid activation record**: the local configuration from before it
is never gone back to, however long the sources are away. -/
theorem fetched_never_back (s : State C) (rec : Record C) (hf : s.fetched = true)
    (hj : (fromRecord ok src s rec).jobs = true) :
    ∃ c, rec = .stored c ∧ (fromRecord ok src s rec).inForce = some c ∧ ok c = true := by
  have hfb : (fallback ok src s).jobs = false := by
    unfold fallback
    split <;> simp [hf]
  cases rec with
  | absent => simp [fromRecord, hfb] at hj
  | damaged => simp [fromRecord, hfb] at hj
  | stored c =>
    by_cases hc : ok c = true
    · exact ⟨c, rfl, by simp [fromRecord, hc], hc⟩
    · simp [fromRecord, hc, hfb] at hj

/-- **C5. A damaged or missing stored copy is never loaded**: with no
fetched configuration in force before, what runs is the last valid local
one, or nothing. -/
theorem damaged_never_loaded (s : State C) (rec : Record C)
    (hr : rec = .damaged ∨ rec = .absent) :
    fromRecord ok src s rec = fallback ok src s := by
  rcases hr with hr | hr <;> subst hr <;> rfl

/-! ## Where bash differed, before 1.5.17

Two places, both written as `stepBash` does them, and both fixed in
1.5.17 (#349):

1. **A rejected pointer file's settings are applied while waiting.** In
   fetch mode, with no usable activation record and no local configuration
   to fall back to, bash reads the local file again for the settings that
   apply while nothing runs (log and spool directories, instance, tick,
   tags), and that file is the one just rejected. PowerShell keeps the last
   valid one's (`$sv.LocalParsed`).
2. **`config.valid` is copied without a look at what was validated.** bash
   validates the file, then copies it; an edit saved in between is copied
   unvalidated. A later rejected edit then falls back to that copy, and
   bash loads it without validating it again. PowerShell compares the
   copy's digest with the one it validated, and keeps neither if they
   differ. Runs are not affected: the bash worker validates the copy its
   launch names, and refuses to run an invalid one. -/

def fallbackBash (s : State C) (file : C) : State C :=
  match s.valid with
  | some v =>
    if !s.fetched && ok v && !src v then { s with inForce := some v, jobs := true }
    else { s with inForce := some file, jobs := false }
  | none => { s with inForce := some file, jobs := false }

def fromRecordBash (s : State C) (file : C) : Record C → State C
  | .absent => fallbackBash ok src s file
  | .damaged => fallbackBash ok src s file
  | .stored c =>
    if ok c then { s with inForce := some c, jobs := true, fetched := true }
    else fallbackBash ok src s file

def stepBash (s : State C) (file saved : C) (rec : Record C) : Option (State C) :=
  if s.seen = some file ∧ s.mode ≠ .start then
    if s.mode = .fetch then some (fromRecordBash ok src s file rec) else some s
  else if ok file = false then
    if s.mode = .start then none
    else if s.mode = .fetch then
      some (fromRecordBash ok src { s with seen := some file, rejected := true } file rec)
    else some { s with seen := some file, rejected := true, inForce := s.valid }
  else if src file = true then
    some (fromRecordBash ok src
      { s with seen := some file, rejected := false, mode := .fetch, pointer := some file }
      file rec)
  else
    some { s with mode := .loc, rejected := false, fetched := false, inForce := some file,
                  jobs := true, valid := some saved, seen := some file }

/-- Nothing loaded yet. -/
def initial : State Nat := ⟨.start, none, none, none, false, none, false, false⟩

/-- `0` is the one invalid configuration. -/
def okN (n : Nat) : Bool := n != 0

/-- **Finding 1, computed.** A host installed with a pointer file (every
file names a source here), no fetch yet. The pointer `5` is loaded; an edit
to `0`, invalid, is rejected. PowerShell keeps `5`'s settings, bash applies
`0`'s. -/
example : (step okN (fun _ => true) initial 5 5 .absent >>=
    fun s => step okN (fun _ => true) s 0 0 .absent).map State.inForce = some (some 5) := rfl

example : (stepBash okN (fun _ => true) initial 5 5 .absent >>=
    fun s => stepBash okN (fun _ => true) s 0 0 .absent).map State.inForce = some (some 0) := rfl

/-- A local configuration `1` in force. `2`, valid, is read; before it is
copied, `0` is saved. -/
def localOne : State Nat := ⟨.loc, some 1, none, some 1, false, some 1, true, false⟩

/-- **Finding 2, computed.** At the next tick `0` is rejected. PowerShell
keeps `2` in force, and `1` to fall back to; bash falls back to the copy,
which is `0`, and puts it in force. -/
example : (step okN (fun _ => false) localOne 2 0 .absent >>=
    fun s => step okN (fun _ => false) s 0 0 .absent).map (fun s => (s.inForce, s.valid)) =
    some (some 2, some 1) := rfl

example : (stepBash okN (fun _ => false) localOne 2 0 .absent >>=
    fun s => stepBash okN (fun _ => false) s 0 0 .absent).map (fun s => (s.inForce, s.valid)) =
    some (some 0, some 0) := rfl

end Vigil.Reload
