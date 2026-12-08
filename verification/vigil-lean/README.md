# Vigil-Lean

A mathematical model of the parts of Vigil's core that decide things from
their inputs alone, written in [Lean 4](https://lean-lang.org), with proofs
that Lean checks. What is proven, what is only checked, and what is not
done is in [docs/proof-register.md](docs/proof-register.md); why these
parts, and what was found while reading for it, is in
[docs/discovery.md](docs/discovery.md).

Lean is never needed to build, install or run Vigil. This folder has its
own workflow (`.github/workflows/verify-vigil.yml`), and nothing outside it
depends on it, except one table it generated
(`tests/conformance/recovery/02-all.table`), which is plain text.

## Running it

```console
$ cd verification/vigil-lean
$ lake build                  # checks every proof
$ lake exe cases calendar     # the calendar check, 1970 to 2400
$ lake exe cases recovery     # every recovery case, as a conformance table
$ lake env lean Audit.lean    # the axioms each theorem rests on
```

`lake` comes with Lean: install [elan](https://github.com/leanprover/elan),
and the version in `lean-toolchain` is fetched on first use.

## Reading the proofs, for an engineer

**A model** is the code written again in a language where statements
about it can be proven. `conclude` in `Vigil/Recovery.lean` is
`vigil_recovery_conclude` written in Lean, line for line. A proof is about
the model; what ties the model to the engines is that it follows them line
for line, and, for recovery, that both engines must give the model's
answers in all 960 cases.

**A theorem** is a statement with a proof. Read the statement first:

```lean
theorem crashed_only_without_outcome (l : Launch) (t : Token) (p : Probe)
    (b : Boot) (s : StateFile) (o : Spool) (h : conclude l t p b s o = .crashed) :
    s ≠ .final ∧ o = .no
```

In words: for any launch record `l`, token `t`, process search `p`, boot
`b`, state file `s` and spool `o` (the things in brackets are inputs), if
(`h :`) the conclusion is `crashed`, then (`:` before the last line) the
state is not final and (`∧`) the spool holds no outcome. `≠` is "not
equal".

**The proof** of that one is

```lean
  cases l <;> cases t <;> cases p <;> cases b <;> cases s <;> cases o <;>
    simp_all [conclude]
```

`cases l` splits the goal into one goal per kind of launch record; after
all six, there are 960 goals, one per combination, with no unknowns left.
`simp_all [conclude]` works each one out: it computes `conclude` and sees
that either the conclusion is not `crashed` (so the "if" is false and there
is nothing to show) or the state and spool are as claimed. If a single case
were wrong, Lean would refuse the proof and show it. That is the difference
from a test: a test checks the cases someone wrote down, a proof all of
them.

**Some proofs need more than every case**, because the inputs are numbers
with no end. The central one in `Vigil/Schedule.lean`:

> Over any run of ticks, the slots decided are in increasing order, so no
> slot is decided twice, whatever the clock does between ticks.

It is proven by *induction*: show it for no ticks at all (nothing is
decided: true), then show that if it holds for the ticks after the first,
it holds with the first in front. That needs two facts about one tick, each
proven on its own: a decided slot is after the cursor and becomes the
cursor (`decided_slot_after_cursor`), and the cursor never moves back
(`cursor_never_moves_back`). Like a ladder: the first rung, and a step from
any rung to the next, reach every rung.

**Where a guarantee stops** is written as carefully as where it holds. The
`example` at the end of `Schedule.lean` computes a case where a slot does
run twice: disable a job, set the clock back, enable it again. The theorem
says "while the job stays enabled" for this reason.

**A guarantee can hold for one engine and not the other.** In
`Vigil/Reload.lean` the theorem that a rejected configuration is never
in force (`step_good`) is proven for the supervisor's decision as
PowerShell makes it, written as `step`. Its proof is an *invariant*:
something true of the supervisor's state before a tick, here "everything
it holds passed validation", is shown to be true after any tick, whatever
the files hold. bash's decision before 1.5.17, written as `stepBash`,
differed in two places, and the `example`s at the end of the file compute
a tick after which bash held a configuration it rejected. Both are fixed
in 1.5.17. The register says what each one did.

## What is assumed

That the clock and its UTC offset are what the system says; that the
cursor read is the one last written; that a held token is a live process.
None of these is modelled: they are what the engines and the operating
system are trusted for. The register lists them per theorem.

## When the code changes

The proofs are about the model, not the code. A change to the engines
that moved away from the model would leave every proof standing, and no
check here can tell: only recovery is also held by test, through the
cases the model computes, which both engines run. So a change to one of
the decisions modelled here is checked against its model by hand, and a
change to what one promises changes the model, its proofs and the
register in the same pull request.
[CONTRIBUTING.md](../../CONTRIBUTING.md#the-core-the-decisions-with-proofs-behind-them)
lists the decisions and their files, and says what that means for a
contributor, who need not know Lean.
