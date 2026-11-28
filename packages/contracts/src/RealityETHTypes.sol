// SPDX-License-Identifier: GPL-3.0-only

pragma solidity ^0.8.4;

/// @notice The answer type a template declares. Drives on-chain answer validation.
enum AnswerType {
    Bool, // 0 — answer {0, 1}
    Uint, // 1 — any uint below uint256(-2), rendered with `decimals`
    SingleSelect, // 2 — answer = index into `outcomes`
    MultipleSelect, // 3 — answer = bitmask over `outcomes`
    Datetime, // 4 — unix timestamp, validated like Uint
    Hash, // 5 — any bytes32
    Assertion // 6 — "boolean with no no": the only substantive answer is 1 (plus invalid/too-soon)
}

/// @notice All inputs for asking (or reopening) a question, passed as one struct.
/// @dev A single struct param keeps the ask/reopen functions well under the legacy (no-via_ir) stack
/// limit and lets callers pass named fields. The text fields are grouped first ("what the question
/// is"), then the governance/economic fields. description/category/lang are asker-supplied free text
/// for template fields that are enabled but not preset (has* true, stored string empty); an empty
/// string means "not supplied" and such a field must be left empty unless the template invites it.
struct AskQuestionArgs {
    uint256 templateId;
    string[] params; // one entry per interpolation slot in the template title
    string[] outcomes; // SingleSelect/MultipleSelect only; empty otherwise
    string description;
    string category;
    string lang;
    address arbitrator;
    uint32 timeout;
    uint32 openingTs;
    uint256 nonce;
    uint256 minBond;
}

/// @notice One tier of a template's bond schedule. As an answer's bond rises past each tier's
/// threshold, that tier's timeout multiplier and extra-fee take effect. See the contract for how the
/// implicit first tier [100, 100, 0] (at minBond) and the per-tier rules are applied.
/// @dev Packs into a single slot (4 + 2 + 1 bytes).
struct BondTier {
    uint32 bondThresholdPct; // threshold as a percentage of minBond; strictly increasing, first > 100
    uint16 timeoutPct; // timeout as a percentage of the base timeout; non-decreasing, first >= 100
    uint8 feePct; // extra arbitrator fee as a percentage of the bond, 0..100, non-decreasing
}

/// @notice A reusable, structured, on-chain question template.
/// @dev title/description/category/lang replace the old delimiter-joined JSON.
/// `hasDescription`/`hasCategory`/`hasLang` drive a tri-state per field:
/// false => unused;
/// true with a non-empty stored string => preset;
/// true with an empty /// stored string => supplied by the asker at ask time.
struct Template {
    // scalars (pack into a single slot: 1+1+4 bools + 20-byte address = 26 bytes)
    AnswerType answerType;
    uint8 decimals; // meaningful only for Uint
    bool hasAnsweredTooSoon; // false => 0xff..fe is a banned answer, not a sentinel
    bool hasDescription;
    bool hasCategory;
    bool hasLang;
    bool arbitratorFromTemplate;
    bool minBondFromTemplate;
    address arbitrator; // packs into the scalar slot
    uint256 minBond; // own slot
    // dynamic fields
    string[] titleParts; // literal segments interleaved with "" interpolation slots
    string[] outcomes; // SingleSelect/MultipleSelect only, length 1..256; empty otherwise
    string description;
    string category;
    string lang;
}
