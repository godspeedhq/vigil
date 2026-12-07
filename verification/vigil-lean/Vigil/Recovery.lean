/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# The recovery conclusion (SPECIFICATION.md §11.3)

Each tick, the supervisor gathers evidence about a job's latest run and
decides what that run is. This file is that decision, as both engines
make it (`vigil_recovery_conclude` in app/lib/posix/recovery.sh,
`Get-VigilRecoveryConclusion` in app/lib/windows/Recovery.ps1), and what
can be proven about it.

Every input takes one of a few values, so there are only
5 × 3 × 4 × 2 × 4 × 2 = 960 cases. A proof here goes through every one of
them. That is a real proof, not a test: nothing is left unchecked.
-/

namespace Vigil.Recovery

/-- The run's launch record: none, held (a worker is claiming it), young
(not held, within the 30-second grace), old (past the grace), or written
during an earlier boot. -/
inductive Launch | none | held | young | old | prevboot
  deriving DecidableEq, Repr

/-- The run token: none, held open by a live process, or there and free. -/
inductive Token | none | held | free
  deriving DecidableEq, Repr

/-- The search for a process carrying the run id: found, not found, failed,
or not made (`-` in the engines). -/
inductive Probe | yes | no | error | notMade
  deriving DecidableEq, Repr

/-- The boot the run started in, against now. -/
inductive Boot | same | changed
  deriving DecidableEq, Repr

/-- The job's state file. `final` is any finished status. -/
inductive StateFile | running | final | unreadable | missing
  deriving DecidableEq, Repr

/-- Whether a spool file holds the run's outcome. -/
inductive Spool | yes | no
  deriving DecidableEq, Repr

inductive Conclusion
  | idle | alive | launching | abandon | finished | crashed | uncertain
  deriving DecidableEq, Repr

/-- The decision, line for line as the engines make it. The order matters:
the launch record first, then a token, then the boot, then the rest. -/
def conclude (l : Launch) (t : Token) (p : Probe) (b : Boot) (s : StateFile)
    (o : Spool) : Conclusion :=
  match l with
  | .held => .alive
  | .prevboot => .abandon
  | .young => .launching
  | .old =>
    match p with
    | .yes => .launching
    | .no => .abandon
    | _ => .uncertain
  | .none =>
    if t = .none ∧ (s = .final ∨ s = .missing) then .idle
    else if t = .held then .alive
    else if b = .changed then
      (if s = .final ∨ o = .yes then .finished else .crashed)
    else if p = .yes then .alive
    else if p = .error then .uncertain
    else if s = .final ∨ o = .yes then .finished
    else .crashed

/-! ## What is proven

Each theorem is stated in the engines' terms and proven by looking at
every case. `cases` splits a goal into one goal per value; `decide` then
checks a goal that has no unknowns left by computing it. -/

/-- **R1a.** A launch record being claimed means the run is alive. -/
theorem held_launch_is_alive (t : Token) (p : Probe) (b : Boot) (s : StateFile)
    (o : Spool) : conclude .held t p b s o = .alive := rfl

/-- **R1b.** With no launch record, a held token means the run is alive,
whatever the boot id says (backlog 54: on macOS and Windows the boot id is
the boot time, which moves when the clock is set). -/
theorem held_token_is_alive (p : Probe) (b : Boot) (s : StateFile) (o : Spool) :
    conclude .none .held p b s o = .alive := by
  cases p <;> cases b <;> cases s <;> cases o <;> decide

/-- **R1.** A run that may be alive is never concluded over: never idle,
finished, crashed or abandoned. "May be alive" is a launch being claimed,
or, with no launch record, a held token. -/
theorem maybe_alive_never_over (l : Launch) (t : Token) (p : Probe) (b : Boot)
    (s : StateFile) (o : Spool)
    (h : l = .held ∨ (l = .none ∧ t = .held)) :
    conclude l t p b s o ≠ .idle ∧ conclude l t p b s o ≠ .finished ∧
      conclude l t p b s o ≠ .crashed ∧ conclude l t p b s o ≠ .abandon := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R2.** A launch is abandoned only when nothing can claim it: it is
from an earlier boot, or past its grace with no process carrying its run
id. -/
theorem abandon_only_when_unclaimable (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .abandon) :
    l = .prevboot ∨ (l = .old ∧ p = .no) := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R3.** A run is recorded `crashed` only when no outcome exists
anywhere: its state is not final and the spool holds none (VIGIL-006). -/
theorem crashed_only_without_outcome (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .crashed) :
    s ≠ .final ∧ o = .no := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R3b.** `finished` only with an outcome. -/
theorem finished_only_with_outcome (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .finished) :
    s = .final ∨ o = .yes := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R4.** `uncertain` only when the process search failed, or was not
made for a launch past its grace (the supervisor always makes it then). -/
theorem uncertain_only_from_probe (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .uncertain) :
    p = .error ∨ (l = .old ∧ p = .notMade) := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R5.** `idle`, nothing to account for, only with no launch record, no
token, and a state that is final or missing. -/
theorem idle_only_when_nothing_left (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .idle) :
    l = .none ∧ t = .none ∧ (s = .final ∨ s = .missing) := by
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]

/-- **R6.** Nothing from an earlier boot is taken for alive unless its token
is held now: with no launch record, a changed boot and no held token, the
run is idle, finished or crashed. -/
theorem earlier_boot_is_over (t : Token) (p : Probe) (s : StateFile) (o : Spool)
    (h : t ≠ .held) :
    conclude .none t p .changed s o = .idle ∨ conclude .none t p .changed s o = .finished ∨
      conclude .none t p .changed s o = .crashed := by
  cases t <;> cases p <;> cases s <;> cases o <;> simp_all [conclude]

/-! ## Every case, for the engines

The list of every value of each input, and the proof that each list is
complete. The program in `Cases.lean` prints a row for each of the 960
cases with this model's conclusion; both engines must give the same
(tests/conformance/recovery/02-all.table). -/

def Launch.all : List Launch := [.none, .held, .young, .old, .prevboot]
def Token.all : List Token := [.none, .held, .free]
def Probe.all : List Probe := [.yes, .no, .error, .notMade]
def Boot.all : List Boot := [.same, .changed]
def StateFile.all : List StateFile := [.running, .final, .unreadable, .missing]
def Spool.all : List Spool := [.yes, .no]

theorem Launch.mem_all (x : Launch) : x ∈ Launch.all := by cases x <;> simp [Launch.all]
theorem Token.mem_all (x : Token) : x ∈ Token.all := by cases x <;> simp [Token.all]
theorem Probe.mem_all (x : Probe) : x ∈ Probe.all := by cases x <;> simp [Probe.all]
theorem Boot.mem_all (x : Boot) : x ∈ Boot.all := by cases x <;> simp [Boot.all]
theorem StateFile.mem_all (x : StateFile) : x ∈ StateFile.all := by cases x <;> simp [StateFile.all]
theorem Spool.mem_all (x : Spool) : x ∈ Spool.all := by cases x <;> simp [Spool.all]

/-! The names the engines' tables use. -/

def Launch.name : Launch → String
  | .none => "none" | .held => "held" | .young => "young" | .old => "old"
  | .prevboot => "prevboot"
def Token.name : Token → String
  | .none => "none" | .held => "held" | .free => "free"
def Probe.name : Probe → String
  | .yes => "yes" | .no => "no" | .error => "error" | .notMade => "-"
def Boot.name : Boot → String
  | .same => "same" | .changed => "changed"
def StateFile.name : StateFile → String
  | .running => "running" | .final => "final" | .unreadable => "unreadable"
  | .missing => "missing"
def Spool.name : Spool → String
  | .yes => "yes" | .no => "no"
def Conclusion.name : Conclusion → String
  | .idle => "idle" | .alive => "alive" | .launching => "launching"
  | .abandon => "abandon" | .finished => "finished" | .crashed => "crashed"
  | .uncertain => "uncertain"

/-- One row per case, in the tables' column order. -/
def rows : List String := Id.run do
  let mut out := []
  for l in Launch.all do
    for t in Token.all do
      for p in Probe.all do
        for b in Boot.all do
          for s in StateFile.all do
            for o in Spool.all do
              out := out ++ [s!"{l.name} {t.name} {p.name} {b.name} {s.name} {o.name} {(conclude l t p b s o).name}"]
  return out

end Vigil.Recovery
