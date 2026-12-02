# reality.eth v4 — Specification & Invariants

Status: draft for internal review / audit input. Covers the **new and changed behaviour in
v4 relative to the audited v3.0**; v3.0 behaviour that is unchanged is out of scope here and
should be reviewed only where v4 touches it.

Two deployables are kept in lockstep and share this spec unless a section says "(ERC20 only)":
- `RealityETH-4.0.sol` — native-value core
- `RealityETH_ERC20-4.0.sol` — ERC20 core

The `v4-2026` branch presents the delta as one logical commit per feature; each invariant below
should be checkable against the final source and, where marked, is a target for the fuzz/invariant
suite, targeted formal verification (SMTChecker/Halmos), and the external audit.

Notation: `INVALID = bytes32(2**256-1)`, `ANSWERED_TOO_SOON = bytes32(2**256-2)`. "Credited" means
added to the internal `balanceOf` ledger (withdrawable), not transferred out.

---

## 1. Review perimeter (what changed vs v3.0)

1. Structured on-chain templates + **typed answer validation** (`_validateAnswer`), now applied to
   **every** recorded answer including arbitrator rulings.
2. **Bond tiers**: optional per-template schedule that scales the answer timeout and charges an
   extra per-tier fee, keyed on the resulting bond.
3. **Treasury**: fees that v3 burned (the 2.5% bond-claim fee, and the new no-arbitrator tier fee)
   are credited to a treasury instead; `address(0)` preserves the burn.
4. **minBond-from-template** and **arbitrator-from-template** (fixed-by-template vs per-question).
5. **Assertion** answer type.
6. ERC20: token settable in the constructor **or** in the clone init window (`setToken`/`setTreasury`).
7. Native value sent with `call` instead of `transfer`.
8. Event shape: `minBond` folded into `LogNewQuestion`, `templateId` indexed.

The old per-question arbitrator fee (`setQuestionFee`) is **removed**; the tier fee replaces it.

---

## 2. Definitions

- **minBond** — the minimum first-answer bond for a question. Fixed by template (`minBondFromTemplate`)
  or supplied per-question. Must be `> 0` for any template that defines bond tiers.
- **bond** — the value credited as the answerer's stake for a given answer (the figure bond rules and
  payouts use). For a tiered template it is *derived* from the value sent (§4), otherwise it equals it.
- **bounty** — value attached to a question to reward answerers; separate from bonds.
- **tier** — a `BondTier{ bondThresholdPct, timeoutPct, feePct }`. There is an implicit tier 0 of
  `(100, 100, 0)` at `minBond`. Thresholds are a percentage of `minBond`; timeout/fee are percentages.
- **treasury** — recipient of otherwise-burned fees. ETH core: `immutable`, set in the constructor.
  ERC20 core: `public`, set in the constructor or via `setTreasury` before the token is set.

---

## 3. Templates & typed answer validation

Each template declares an `AnswerType`. `_validateAnswer(questionId, answer)` runs on every recorded
answer (user **and** arbitrator) and must hold:

- `answer == INVALID` → always accepted (type-independent; no storage read needed).
- `answer == ANSWERED_TOO_SOON` → accepted iff `template.hasAnsweredTooSoon`.
- else by type:
  - `Bool` → `answer ≤ 1`
  - `Assertion` → `answer == 1` (the only substantive value; INVALID/too-soon handled above)
  - `SingleSelect` → `answer < outcomeCount`
  - `MultipleSelect` → no set bit at index `≥ outcomeCount` (i.e. `outcomeCount == 256` or `answer >> outcomeCount == 0`)
  - `Uint` / `Datetime` / `Hash` → any `bytes32`
- `outcomeCount` is the template's preset outcome count if it presets any, else the asker-supplied count;
  select types must have `1..256` outcomes; non-select types must have none.

**Invariants**
- **V-1** Every stored `bestAnswer` (via user path *or* `submitAnswerByArbitrator`) satisfies
  `_validateAnswer` for its question's template. *(new: arbitrator path included)*
- **V-2** `_validateAnswer` performs no state change and reads no storage before the `INVALID` early return.
- **V-3** A non-select template can never carry outcomes; a select template always has `1..256`.

---

## 4. Bond tiers — the core new mechanism

A template may attach `BondTier[] tiers` (via the `createTemplate(Template, BondTier[])` overload).
`_validateBondTiers` enforces at creation:

- `tiers.length ≤ 255`.
- `bondThresholdPct` **strictly increasing**, and the first is `> 100` (above the implicit tier 0).
- `timeoutPct` **non-decreasing**, and `≥ 100` (first compared against the implicit 100).
- `feePct` **non-decreasing** and `≤ 100`.

At answer time the user sends a single payment `value = bond + fee`. `_applyBondTiers(questionId, value)`
splits it and picks the timeout multiplier. Let `minBond = _minBondOf(q)` (`> 0` guaranteed when tiers
exist). Walking tiers in ascending order with `feePct` = the last-covered tier's fee (starting 0),
`timeoutPct` starting 100, for tier `i` with `threshold = minBond * bondThresholdPct_i`:

1. If `value*10000 < threshold*(100 + feePct)` → the bond stays in the current tier; stop walking.
2. Else if `value*10000 < threshold*(100 + feePct_i)` → **gap**: the value clears the threshold but can't
   also cover tier `i`'s fee. Set `bond = (threshold - 1)/100` (the highest bond strictly below the
   threshold = the lower tier's max), `fee = value - bond`, keep the **lower** tier's `timeoutPct`, return.
3. Else adopt tier `i`'s `feePct` and `timeoutPct` and continue to tier `i+1`.

After the loop: `bond = value*100/(100 + feePct)`, `fee = value - bond`.

No tiers → `(bond, fee, timeoutPct) = (value, 0, 100)`.

`getAnswerFeeForBond(q, targetBond)` is the inverse used by UIs: the fee to add so that posting
`targetBond + fee` records a bond of `targetBond` — the highest tier whose threshold `targetBond` reaches,
times `targetBond` (`targetBond * feePct / 100`). `getBondSettingsForValue` exposes the full split +
`effectiveTimeout` for a prospective `value`.

**Invariants** (prime fuzz / FV targets)
- **B-1 (exact split)** For all `value`: `bond + fee == value`. No wei created or lost in the split.
- **B-2 (passthrough)** No tiers ⇒ `(value, 0, 100)`.
- **B-3 (monotone bond)** `value1 ≤ value2 ⇒ bond(value1) ≤ bond(value2)` (continuous, non-decreasing;
  the gap pins at the lower tier's max then resumes).
- **B-4 (fee bounded by bond)** `fee ≤ bond` for all `value` (holds in the covered case because
  `feePct ≤ 100`, and in the gap because `value ≤ bond*(100+feePct_i)/100`).
- **B-5 (timeout bounds)** returned `timeoutPct ≥ 100`; `effectiveTimeout ∈ [baseTimeout, 365 days]`
  (`baseTimeout` is validated `< 365 days` at ask; clamp at 365 days prevents `finalizeTs` overflow).
- **B-6 (gap tie-break, design choice)** A value that reaches tier `i`'s threshold but can't cover tier
  `i`'s fee records the **lower** tier's bond/timeout with the surplus as fee — never the higher tier.
- **B-7 (validation)** `_validateBondTiers` rejects anything violating the §4 creation rules; a stored
  schedule always satisfies them.
- **B-8 (minBond required)** A template with tiers requires `minBond > 0` (`MinBondRequiredForBondTiers`);
  enforced before a tiered question can be asked.
- **B-9 (inverse consistency)** Posting `value = targetBond + getAnswerFeeForBond(q, targetBond)` records
  a bond equal to `targetBond` up to integer-division rounding (document the exact rounding direction).

---

## 5. Bond rules (`_requireBondValid`)

Applied to the *derived* bond (not the raw value):
- **BR-1** `bond > 0` (`BondMustBePositive`).
- **BR-2** First answer: `bond ≥ minBond` (`BondMustExceedTheMinimum`).
- **BR-3** Subsequent answers: `bond ≥ 2 × previousBond` (`BondMustBeDoubleAtLeastPreviousBond`).

---

## 6. Fees & treasury (value conservation)

- **Bond-claim fee**: on claim, every bond except the last is docked `1/BOND_CLAIM_FEE_PROPORTION` (40 → 2.5%);
  the docked amount is credited to `treasury` (v3 left it in the contract, i.e. burned). `treasury == address(0)`
  reproduces the burn.
- **Tier fee**: the `fee` from §4 is credited to the question's arbitrator, or to `treasury` when there is no
  arbitrator (`address(0)` treasury then burns it). `LogBondTierFeePaid` is emitted.

**Invariants**
- **F-1 (claim-fee conservation)** claimant payout + `treasury` credit == the pre-fee amount; nothing lost.
- **F-2 (tier-fee conservation)** the `fee` split out in §4 is credited in full to exactly one recipient
  (arbitrator or treasury); `bond + fee` of the payment is fully accounted.
- **F-3 (no burn unless 0x0)** value only leaves the `balanceOf` ledger as a genuine burn when the relevant
  `treasury` is `address(0)`.

---

## 7. Arbitration (changed)

- `submitAnswerByArbitrator` / `assignWinnerAndSubmitAnswerByArbitrator`: only the question's arbitrator,
  only while pending arbitration, `answerer != 0`. The answer is now **validated** (§3, V-1) and recorded
  with bond `0`, finalising immediately (no timeout advance).
- Trust model: the arbitrator is the final adjudicator. Validation restricts the *form* of the ruling to the
  template's type (plus the sentinels); it does **not** and cannot constrain the ruling to be "correct".

**Invariants**
- **A-1** Arbitrator answer obeys V-1.
- **A-2** Only `onlyArbitrator` + `statePendingArbitration` may call; `answerer != 0`.
- **A-3** Finalisation via arbitrator sets `finalizeTs = now` (does not extend the timeout).

---

## 8. ERC20 specifics (ERC20 core only)

- Two deploy paths: direct (`constructor(token, treasury)`) or clone (token `0x0` at construction, then
  `setTreasury` then `setToken` in the init window; each reverts once the token is set —
  `TokenCanOnlyBeInitializedOnce`).
- Token requirements (documented at `setToken`): exact 1:1 transfers (no fee-on-transfer / deflationary),
  no rebasing, no transfer hooks/callbacks (ERC777-style ⇒ reentrancy), `transfer`/`transferFrom` return a bool,
  and max issuance far below `~2**256/10000` (the tier-fee math scales a bond by up to 10000).
- Checks-effects-interactions on deposit / reopen / factory paths; fee credit (effect) precedes the token
  pull (interaction).

**Invariants**
- **E-1 (init window)** `setToken`/`setTreasury` succeed only before the token is set; never twice.
- **E-2 (CEI)** no external token call precedes a state effect it could reenter; one-per-token factory guard holds.
- **E-3 (no phantom tokens)** internal `balanceOf` accounting never credits more than was actually pulled
  (relies on the 1:1 token assumption above).

---

## 9. Global invariants

- **G-1 (value conservation)** No operation creates or destroys value. ETH core: contract ETH balance ==
  Σ `balanceOf` + outstanding bounties/bonds held for live questions (state a precise accounting equation and
  fuzz it across ask/answer/claim/withdraw/reopen/arbitrate). ERC20 core: same against the token balance,
  modulo the 1:1 token assumption. *(Primary invariant-test target.)*
- **G-2 (access control)** state-changing entrypoints enforce their modifiers (`onlyArbitrator`, `stateX`,
  owner-gated factory/treasury setters).
- **G-3 (state machine)** a question moves open → (pending arbitration?) → finalized monotonically; no answer
  after finalization; `finalizeTs` only set forward within bounds (B-5).
- **G-4 (reentrancy)** no entrypoint is exploitable via reentrancy given the ERC20 token assumptions (E-3) and
  CEI (E-2); the native path uses `call` with an explicit success check.

---

## 10. Trust model & assumptions

- **Arbitrator** is trusted to adjudicate; bounded only by V-1 (form), not correctness.
- **Treasury** is a chosen address; `address(0)` means "burn". No access control on the funds beyond normal
  `balanceOf` withdrawal by that address.
- **ERC20 token** is well-behaved per §8; pathological tokens fail safe by reverting, never by losing funds.
- **minBond > 0** for every tiered template.
- Browser/`block.timestamp`-based finalisation semantics inherited from v3 are unchanged.

---

## 11. Invariant → coverage map (fill in as the suite grows)

| ID | Property | Covered by | Status |
|----|----------|-----------|--------|
| B-1,4,6 | split / fee≤bond / gap | `V4BondTiers*` + `V4BondTiersFuzz::testFuzz_split_exact_and_fee_le_bond` | unit ✓, fuzz ✓ |
| B-3 | monotone bond | `V4BondTiersFuzz::testFuzz_bond_monotonic` | fuzz ✓ |
| B-5 | timeout bounds | `V4BondTiersFuzz::testFuzz_timeout_bounds` + `V4BondTiers*` | ✓ |
| B-7,8 | tier validation / minBond | `V4BondTiers*` (+ `test_create_rejects_bond_tiers_with_template_fixed_zero_minbond`) | unit ✓ |
| B-9 | getAnswerFeeForBond inverse | `V4BondTiers*::test_getAnswerFeeForBond_roundtrips_at_minimum` + `V4BondTiersFuzz::testFuzz_fee_for_bond_inverse` | ✓ |
| V-1 | answer always valid (incl. arbitrator) | `V4Template*` (user path) + `V4Template*::test_arbitrator_ruling_must_pass_validation` + `V4AnswerValidFuzz*` (fuzz vs spec oracle, all types) | ✓ |
| V-1b | no substantive answer collides with a sentinel | `V4AnswerValidFuzz*::test_multiselect_cap_no_sentinel_collision` + `testFuzz_*` (accepted select answers `< ANSWERED_TOO_SOON`) | ✓ (both cores) |
| V-3 | select outcomeCount in `1..250`; sentinels gated | `V4AnswerValidFuzz*` (boundary + too-soon gating) + `V4Template*` select-cap tests | ✓ |
| F-1 | claim-fee → treasury conserved | `BondClaim::test_claim_fee_conserved_to_treasury` | ✓ (both cores) |
| F-2,3 | tier-fee conserved / no burn unless 0x0 | `V4Conservation*`, `V4BondTiers*` | ✓ |
| G-1 | value conservation | `V4Conservation`/`V4ConservationERC20` (ask/answer/fund/withdraw) + `V4ClaimConservation`/`V4ClaimConservationERC20` (full lifecycle incl. finalize+claim) | invariant ✓ (both cores, incl. claims) |
| E-1..3 | ERC20 init / CEI | `Factory`, `ReentrancyERC20`, `V4ConservationERC20` (pull path) | partial |

Status: the B-series properties are covered by `V4BondTiersFuzz` (fuzz) and the conservation
invariant suites (`V4Conservation*`, `V4ClaimConservation*`) cover F-1..3 and G-1. Remaining assurance
options (not yet done): SMTChecker/Halmos on B-1/B-3/B-4 and G-1, and mutation testing to validate that
the suite actually catches regressions.
