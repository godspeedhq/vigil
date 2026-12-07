/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# The spool's bounds (SPECIFICATION.md §4.5)

Before it delivers, the sender keeps the spool within two limits:

* **Age:** a queued file whose name starts with an epoch older than
  `max_age` is dropped (`reason=too_old`); `0s` is no limit.
* **Size:** while the backends' queues together are over `max_mb`, files are
  dropped one at a time, oldest first (or newest, `when_full =
  drop_newest`), across every queue (`reason=spool_full`).

As both senders do it: app/lib/posix/sender.sh and
app/lib/windows/Sender.ps1, the age limit and the size cap before delivery.
Files are taken in the order of their names (with the backend's name after,
for equal names), which is oldest first because a name starts with its
epoch.
-/

namespace Vigil.Spool

/-- A queued file: its place in the order, and its size in bytes. -/
structure QFile (κ : Type) where
  key : κ
  size : Nat

def total {κ : Type} : List (QFile κ) → Nat
  | [] => 0
  | f :: fs => f.size + total fs

/-- The size cap: drops files from the front of the list, in turn, while the
total is over `max`. Returns what is dropped and what is kept. The engines
walk the same list, subtracting each file's size from the total. -/
def cap {κ : Type} (max : Nat) : List (QFile κ) → List (QFile κ) × List (QFile κ)
  | [] => ([], [])
  | f :: fs =>
    if total (f :: fs) ≤ max then ([], f :: fs)
    else ((cap max fs).1.cons f, (cap max fs).2)

/-- What is dropped, then what is kept, is the list as it was: nothing is
lost but what is dropped, and the order is kept. -/
theorem cap_split {κ : Type} (max : Nat) (fs : List (QFile κ)) :
    (cap max fs).1 ++ (cap max fs).2 = fs := by
  induction fs with
  | nil => rfl
  | cons f fs ih =>
    simp only [cap]
    split
    · rfl
    · simp [ih]

/-- **B1.** What is kept fits: its total is at most `max`. -/
theorem kept_fits {κ : Type} (max : Nat) (fs : List (QFile κ)) :
    total (cap max fs).2 ≤ max := by
  induction fs with
  | nil => simp [cap, total]
  | cons f fs ih =>
    simp only [cap]
    split
    · rename_i h; simpa using h
    · simpa using ih

/-- **B2.** Nothing is dropped from a spool that fits. -/
theorem nothing_dropped_when_fits {κ : Type} (max : Nat) (fs : List (QFile κ))
    (h : total fs ≤ max) : (cap max fs).1 = [] := by
  cases fs with
  | nil => rfl
  | cons f fs =>
    simp only [cap]
    rw [if_pos h]

/-- **B3.** No more is dropped than needed: keeping any of the dropped files
(dropping fewer than were dropped) would leave the spool over `max`. -/
theorem dropped_no_more_than_needed {κ : Type} (max : Nat) :
    ∀ (fs : List (QFile κ)) (n : Nat), n < (cap max fs).1.length → max < total (fs.drop n) := by
  intro fs
  induction fs with
  | nil => intro n h; simp [cap] at h
  | cons f fs ih =>
    intro n h
    simp only [cap] at h
    split at h
    · simp at h
    · rename_i hover
      simp at h
      cases n with
      | zero => simp only [List.drop_zero]; omega
      | succ m =>
        simp only [List.drop_succ_cons]
        exact ih m (by omega)

/-- **B4.** With the files in order, every file dropped comes before every
file kept: `drop_oldest` drops the oldest, `drop_newest` (the same list
reversed) the newest. -/
theorem dropped_before_kept {κ : Type} (r : κ → κ → Prop) (max : Nat)
    (fs : List (QFile κ)) (hs : fs.Pairwise (fun a b => r a.key b.key)) :
    ∀ a ∈ (cap max fs).1, ∀ b ∈ (cap max fs).2, r a.key b.key := by
  have hsplit := cap_split max fs
  rw [← hsplit] at hs
  exact (List.pairwise_append.mp hs).2.2

/-! ## The age limit -/

/-- A queued file's epoch, read from the start of its name: `none` when the
name does not start with one, and such a file is never dropped for its age. -/
def tooOld (maxAge now : Nat) (epoch : Option Nat) : Bool :=
  match epoch with
  | some t => maxAge > 0 && decide (t + maxAge < now)
  | none => false

/-- **B5.** With `max_age = 0s` nothing is dropped for its age. -/
theorem no_age_limit (now : Nat) (e : Option Nat) : tooOld 0 now e = false := by
  cases e <;> simp [tooOld]

/-- **B6.** Otherwise a file is dropped for its age exactly when its name
starts with an epoch more than `max_age` before now. -/
theorem too_old_iff (maxAge now t : Nat) (h : 0 < maxAge) :
    tooOld maxAge now (some t) = true ↔ t + maxAge < now := by
  simp [tooOld, h]

end Vigil.Spool
