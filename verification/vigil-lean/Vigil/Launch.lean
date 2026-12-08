/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# Two launchers (SPECIFICATION.md §8)

The supervisor is not the only one that starts a run: `vigil run` starts
one by hand, outside the tick. Neither trusts what it saw before it wrote.
Each launcher:

1. writes its own launch record, `state/locks/<job>.<run>.launch`;
2. lists the job's launch records, then, in a second listing, its tokens;
3. goes ahead if neither listing returned a name but its own; otherwise it
   removes its record and starts nothing: it gives way.

A worker claims its launch by turning the record into its token: bash
renames one to the other; PowerShell makes the token, then deletes the
record. Either way the token is there before the record goes. The token
stays for as long as the run is active (§4.3, §11.2).

As app/lib/posix/worker.sh (`vigil_launch_alone`, `vigil_launch`,
`vigil_worker`), app/lib/posix/supervisor.sh (`_vigil_sup_start`) and
app/vigil (`run`) do it, and app/lib/windows/Worker.ps1
(`Test-VigilLaunchAlone`, `New-VigilLaunch`, `Invoke-VigilWorker`),
app/lib/windows/Supervisor.ps1 and app/vigil.ps1 the same.

Time is a number. A file is there over an interval of it. A listing of a
directory is not one instant either: it takes time, and a file made or
deleted while it runs may or may not be in it. All that is assumed of a
listing is what both systems promise: a name that is there for the whole
listing is returned, and a name that is not there at any moment of it is
not.
-/

namespace Vigil.Launch

/-- A file's life in `state/locks`: there from `born`, until `gone`. -/
structure Life where
  born : Nat
  gone : Nat
  deriving Repr

/-- The file is there at time `t`. -/
abbrev Life.there (f : Life) (t : Nat) : Prop := f.born ≤ t ∧ t < f.gone

/-- One listing of `state/locks`, from `opens` to `closes`. -/
structure Listing where
  opens : Nat
  closes : Nat
  ordered : opens ≤ closes := by decide

/-- What a listing must return: a name there for the whole of it. -/
abbrev Listing.mustSee (l : Listing) (f : Life) : Prop :=
  f.born ≤ l.opens ∧ l.closes < f.gone

/-- What a listing may return: a name there at some moment of it. -/
abbrev Listing.maySee (l : Listing) (f : Life) : Prop :=
  f.born ≤ l.closes ∧ l.opens < f.gone

/-- One launcher's attempt: its record written at `wrote`, then the two
listings, records first. -/
structure Attempt where
  wrote : Nat
  records : Listing
  tokens : Listing
  afterWrite : wrote ≤ records.opens := by decide
  inTurn : records.closes ≤ tokens.opens := by decide

/-- A launch that went ahead and was claimed: its record, then its token,
there before the record goes. -/
structure Run where
  record : Life
  token : Life
  handOver : token.born ≤ record.gone := by decide

/-- A run is active while its token is there. -/
abbrev Run.active (r : Run) (t : Nat) : Prop := r.token.there t

/-- An attempt that went ahead did not see the run in either listing: so
neither listing was one that had to return it. -/
abbrev Missed (a : Attempt) (r : Run) : Prop :=
  ¬ a.records.mustSee r.record ∧ ¬ a.tokens.mustSee r.token

/-- The run attempt `a` started: its record is the one `a` wrote, and its
worker is started, and claims, only once `a` has looked. -/
abbrev StartedBy (a : Attempt) (r : Run) : Prop :=
  r.record.born = a.wrote ∧ a.tokens.closes ≤ r.token.born

/-! ## Of two launchers, the second to write sees the first -/

/-- L1. A run whose launch record was written no later than an attempt's
own, and which that attempt did not see, was over before the run the
attempt started was claimed. Its record was there for the whole records
listing, or its token, made before the record went, for the whole tokens
listing; or the run had ended. -/
theorem second_sees_first (a : Attempt) (first later : Run)
    (before : first.record.born ≤ a.wrote) (missed : Missed a first)
    (started : a.tokens.closes ≤ later.token.born) :
    first.token.gone ≤ later.token.born := by
  have hw := a.afterWrite
  have ht := a.inTurn
  have hh := first.handOver
  obtain ⟨m1, m2⟩ := missed
  by_cases hr : a.records.closes < first.record.gone
  · exact (m1 ⟨by omega, hr⟩).elim
  · by_cases hk : a.tokens.closes < first.token.gone
    · exact (m2 ⟨by omega, hk⟩).elim
    · omega

/-- L2. Two launches that both went ahead, each without seeing the other,
are never active at the same moment, whoever wrote first. -/
theorem never_side_by_side (a b : Attempt) (A B : Run)
    (hA : StartedBy a A) (hB : StartedBy b B)
    (aMissed : Missed a B) (bMissed : Missed b A) :
    ∀ t, ¬ (A.active t ∧ B.active t) := by
  intro t ⟨⟨ta1, ta2⟩, ⟨tb1, tb2⟩⟩
  obtain ⟨hAw, hAc⟩ := hA
  obtain ⟨hBw, hBc⟩ := hB
  rcases Nat.le_total a.wrote b.wrote with h | h
  · have := second_sees_first b A B (by omega) bMissed hBc
    omega
  · have := second_sees_first a B A (by omega) aMissed hAc
    omega

/-! ## Under `on_uncertain = replace`, launch records only

When a run is uncertain and the job says `replace` (§11.4), the supervisor
starts a run beside it on purpose. Its token is there, so before 1.5.18
the supervisor counted launch records only. That passed over every token,
not only the uncertain run's: a run another launcher started and claimed
before the supervisor wrote was not seen. Since 1.5.18 (#353) only the
uncertain run's token is passed over, and every other run is as
`second_sees_first` has it. -/

/-- A `vigil run`: written at 0, claimed at 2, active until 100. -/
def byHand : Run := { record := ⟨0, 2⟩, token := ⟨2, 100⟩ }

/-- The supervisor's attempt, beside an uncertain run: written at 5, its
records listed from 6 to 7. -/
def replacing : Attempt :=
  { wrote := 5, records := { opens := 6, closes := 7 }, tokens := { opens := 7, closes := 7 } }

/-- The run it starts: claimed at 9. -/
def replacement : Run := { record := ⟨5, 9⟩, token := ⟨9, 50⟩ }

/-- Counting launch records only, the supervisor does not see the run by
hand (its record became its token at 2), and both are active at 10. -/
example : StartedBy replacing replacement ∧ ¬ replacing.records.mustSee byHand.record ∧
    ¬ replacing.records.maySee byHand.record ∧
    byHand.active 10 ∧ replacement.active 10 := by decide

/-- Counting its tokens too, it had to see it. -/
example : replacing.tokens.mustSee byHand.token := by decide

/-! ## `vigil run`'s second look

A `vigil run` that gave way waits a moment, `1 + (its process id mod 10)/10`
seconds, looks again, and if nothing is there makes a second attempt; if
that one gives way too, it says another run is being started and exits 4.
The supervisor does not look again: its slot is counted `skipped`. -/

/-- L3. Of two `vigil run`s that gave way to each other, the one whose
second attempt begins once the other's first record has gone, and ends
before the other's second record is written, cannot see the other at all:
it goes ahead. -/
theorem earlier_sees_nothing (a : Attempt) (otherFirst otherSecond : Life)
    (gone : otherFirst.gone ≤ a.records.opens)
    (notYet : a.tokens.closes < otherSecond.born) :
    ¬ a.records.maySee otherFirst ∧ ¬ a.records.maySee otherSecond ∧
      ¬ a.tokens.maySee otherFirst ∧ ¬ a.tokens.maySee otherSecond := by
  have ht := a.inTurn
  have hr := a.records.ordered
  have hk := a.tokens.ordered
  refine ⟨?_, ?_, ?_, ?_⟩ <;> intro ⟨h1, h2⟩ <;> omega

/-- Two `vigil run`s whose process ids end in the same digit wait as long
as each other. Written at 0, they saw each other's records (removed at 3)
and gave way; after the same wait both write again at 10, and each must
see the other's second record (removed at 13): both give way again, and
neither starts. -/
def firstTry : Attempt :=
  { wrote := 0, records := { opens := 1, closes := 1 }, tokens := { opens := 2, closes := 2 } }
def secondTry : Attempt :=
  { wrote := 10, records := { opens := 11, closes := 11 }, tokens := { opens := 12, closes := 12 } }

example : firstTry.records.mustSee ⟨0, 3⟩ ∧ secondTry.records.mustSee ⟨10, 13⟩ := by decide

end Vigil.Launch
