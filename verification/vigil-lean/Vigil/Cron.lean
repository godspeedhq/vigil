/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# Cron, the calendar and the shift (SPECIFICATION.md §7.2, §7.10)

What is proven here, and what is only checked (see docs/proof-register.md):

* what one item of a cron field selects (S1);
* how the two day fields combine, and that an expression refused for
  naming no real date never matches one (S2, one direction);
* that a job's shift is below its bound (S8).

The calendar arithmetic both engines use is written here as they write it,
and checked by computation for every day from 1970 to 2400 by the program
in Cases.lean: checked, not proven (S3).
-/

namespace Vigil.Cron

/-! ## One item of a field

`a-b/n` selects a, a+n, a+2n, ... up to b. `*` is the field's whole range,
`a` alone is `a-a`, and `a/n` is `a` to the end of the range. So every item
is a range and a step, and the engines walk it the same way:
`a = a + step` while `a ≤ b`. -/

/-- The values item `a-b/n` selects, walked as the engines walk it. -/
def item (a b n : Nat) : List Nat :=
  (List.range (b + 1 - a)).filter (fun k => k % n == 0) |>.map (· + a)

/-- **S1.** A value is selected exactly when it lies between the ends and
is a whole number of steps from the first. -/
theorem mem_item (a b n v : Nat) :
    v ∈ item a b n ↔ a ≤ v ∧ v ≤ b ∧ (v - a) % n = 0 := by
  simp only [item, List.mem_map, List.mem_filter, List.mem_range, beq_iff_eq]
  constructor
  · rintro ⟨k, ⟨hk, hm⟩, rfl⟩
    refine ⟨Nat.le_add_left a k, by omega, ?_⟩
    rw [Nat.add_sub_cancel]
    exact hm
  · rintro ⟨h1, h2, h3⟩
    exact ⟨v - a, ⟨by omega, h3⟩, by omega⟩

/-! ## The two day fields

When the day-of-month field or the day-of-week field *starts with* `*`, a
day must match both; otherwise it may match either (§7.10). The rule looks
at how a field is written, not at what it holds. -/

/-- Whether a day matches, from: its month is chosen, its day of the month
is chosen, its weekday is chosen, and whether each day field starts with
`*`. -/
def dayMatches (monthOk domOk dowOk domStar dowStar : Bool) : Bool :=
  monthOk && (if domStar || dowStar then domOk && dowOk else domOk || dowOk)

/-- `1-31` and `*/1` select the same days of the month, yet with a weekday
field of `mon` the first runs on every day (either may match) and the second
on Mondays only (both must). Written down so that nobody "simplifies" the
rule into one about the values. -/
example : dayMatches true true false false false = true ∧
    dayMatches true true false true false = false := by decide

/-- The days a month can have, as validation counts them: February 29. -/
def tableLen : Nat → Nat
  | 2 => 29
  | 4 => 30
  | 6 => 30
  | 9 => 30
  | 11 => 30
  | _ => 31

def leap (y : Nat) : Bool := y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)

/-- The days a month has in year `y`. -/
def monthLen (y m : Nat) : Nat := if m = 2 then (if leap y then 29 else 28) else tableLen m

theorem monthLen_le (y m : Nat) : monthLen y m ≤ tableLen m := by
  unfold monthLen
  split
  · subst_vars; split <;> decide
  · exact Nat.le_refl _

/-- Validation refuses an expression whose weekday field starts with `*` and
whose day-of-month field does not, when no chosen month has a chosen day,
counting with `tableLen`. -/
def namesNoRealDate (mon dom : Nat → Bool) : Prop :=
  ∀ m, mon m = true → ∀ d, 1 ≤ d → d ≤ tableLen m → dom d = false

/-- **S2 (one direction).** Such an expression never matches a real date:
whatever the year, month and day, and whatever the weekday. -/
theorem refused_never_matches (mon dom : Nat → Bool) (h : namesNoRealDate mon dom)
    (y m d : Nat) (w : Bool) (hd1 : 1 ≤ d) (hd2 : d ≤ monthLen y m) :
    dayMatches (mon m) (dom d) w false true = false := by
  unfold dayMatches
  cases hm : mon m with
  | false => rfl
  | true =>
    have := h m hm d hd1 (Nat.le_trans hd2 (monthLen_le y m))
    simp [this]

/-! ## The calendar, as the engines compute it

Howard Hinnant's `days_from_civil` and `civil_from_days`, in natural numbers,
for years from 1970 (bash `_vigil_sched_days`, `_vigil_sched_format`;
PowerShell `Get-VigilCivilDays`, `Format-VigilSlot`). -/

def daysFromCivil (y m d : Nat) : Nat :=
  let y' := if m ≤ 2 then y - 1 else y
  let mp := if m ≤ 2 then m + 9 else m - 3
  let era := y' / 400
  let yoe := y' - era * 400
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + (153 * mp + 2) / 5 + d - 1
  era * 146097 + doe - 719468

def civilFromDays (n : Nat) : Nat × Nat × Nat :=
  let z := n + 719468
  let era := z / 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  (if m ≤ 2 then y + 1 else y, m, d)

/-- Day 0, 1970-01-01, was a Thursday: weekday 4, Sunday being 0. -/
def weekday (n : Nat) : Nat := (n + 4) % 7

/-- Walks every day from 1970-01-01 to 2400-12-31 by the plain rule (the
next day of the month, or the 1st of the next month, or of the next year)
and checks the engines' formulas against it at each: the date from the day
number, the day number from the date, and the weekday. Returns the number
of days checked and the first day that disagrees, if any. -/
def checkCalendar : Nat × Option Nat := Id.run do
  let mut y := 1970
  let mut m := 1
  let mut d := 1
  let mut w := 4
  let mut n := 0
  let mut bad : Option Nat := none
  while y ≤ 2400 do
    if bad.isNone && (civilFromDays n != (y, m, d) || daysFromCivil y m d != n || weekday n != w) then
      bad := some n
    n := n + 1
    w := (w + 1) % 7
    if d < monthLen y m then
      d := d + 1
    else if m < 12 then
      d := 1
      m := m + 1
    else
      d := 1
      m := 1
      y := y + 1
  return (n, bad)

/-! ## The shift (§7.2)

32-bit FNV-1a over the job id's bytes, modulo the smaller of the interval
and 300 seconds. -/

def fnv1a (bytes : List Nat) : Nat :=
  bytes.foldl (fun h c => ((h ^^^ c) * 16777619) % 4294967296) 2166136261

def shift (bytes : List Nat) (every : Nat) : Nat :=
  let w := min every 300
  if w ≤ 1 then 0 else fnv1a bytes % w

/-- **S8.** A job's shift is below its interval and below five minutes, so
it never moves a slot into the next one. It depends on the id alone. -/
theorem shift_lt (bytes : List Nat) (every : Nat) (h : 1 < every) :
    shift bytes every < min every 300 := by
  have hw : 1 < min every 300 := Nat.lt_min.mpr ⟨h, by decide⟩
  simp only [shift]
  rw [if_neg (Nat.not_le.mpr hw)]
  exact Nat.mod_lt _ (Nat.lt_trans Nat.zero_lt_one hw)

end Vigil.Cron
