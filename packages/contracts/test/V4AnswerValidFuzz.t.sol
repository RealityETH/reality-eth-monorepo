// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_v4_0} from "../src/RealityETH-4.0.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";

/// Property/fuzz tests for answer validation on the ETH core (see V4_SPEC_AND_INVARIANTS.md, V-invariants).
/// Drives the real public isProposedAnswerValid against real questions created through the normal flow --
/// concrete execution, so (unlike the abandoned Halmos attempt) storage is read correctly. The headline
/// property is sentinel non-collision: no substantive select-answer can occupy a sentinel value
/// (INVALID = 2**256-1, ANSWERED_TOO_SOON = 2**256-2).
contract V4AnswerValidFuzzTest is Test {
    RealityETH_v4_0 internal rc;
    address internal arb = address(0xA4B);
    uint32 internal constant TIMEOUT = 30;

    bytes32 internal constant INVALID = bytes32(type(uint256).max);
    bytes32 internal constant TOO_SOON = bytes32(type(uint256).max - 1);
    uint16 internal constant MAX_SELECT_OUTCOMES = 250;

    // One question per (answer type, too-soon flag, outcome count) configuration under test.
    bytes32[] internal qids;
    AnswerType[] internal types;
    uint256[] internal outcomeCounts;
    bool[] internal tooSoons;

    // Named handles for the targeted boundary tests.
    bytes32 internal qBool;
    bytes32 internal qAssertion;
    bytes32 internal qSingle5;
    bytes32 internal qSingle250;
    bytes32 internal qMulti5;
    bytes32 internal qMulti250;

    function setUp() public {
        rc = new RealityETH_v4_0(address(0));
        vm.deal(address(this), type(uint128).max);

        qBool = _register(AnswerType.Bool, false, 0);
        _register(AnswerType.Bool, true, 0); // too-soon enabled
        _register(AnswerType.Assertion, true, 0);
        qAssertion = _register(AnswerType.Assertion, false, 0);
        qSingle5 = _register(AnswerType.SingleSelect, false, 5);
        qSingle250 = _register(AnswerType.SingleSelect, true, MAX_SELECT_OUTCOMES); // boundary: max outcomes
        qMulti5 = _register(AnswerType.MultipleSelect, false, 5);
        qMulti250 = _register(AnswerType.MultipleSelect, true, MAX_SELECT_OUTCOMES); // boundary: max outcomes
        _register(AnswerType.Uint, false, 0); // freeform: accepts any non-sentinel
    }

    // ----- helpers -----

    function _one(string memory s) internal pure returns (string[] memory a) {
        a = new string[](1);
        a[0] = s;
    }

    function _none() internal pure returns (string[] memory) {
        return new string[](0);
    }

    function _outcomes(uint256 n) internal pure returns (string[] memory a) {
        a = new string[](n);
        for (uint256 i = 0; i < n; i++) {
            a[i] = "opt";
        }
    }

    function _register(AnswerType at, bool tooSoon, uint256 nOutcomes) internal returns (bytes32 qid) {
        Template memory t;
        t.answerType = at;
        t.hasAnsweredTooSoon = tooSoon;
        t.titleParts = _one(""); // one interpolation slot, filled by one param below
        t.outcomes = _outcomes(nOutcomes);
        uint256 id = rc.createTemplate(t);
        qid = rc.askQuestion(AskQuestionArgs(id, _one("Q"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0));
        qids.push(qid);
        types.push(at);
        outcomeCounts.push(nOutcomes);
        tooSoons.push(tooSoon);
    }

    function _b(uint256 v) internal pure returns (bytes32) {
        return bytes32(v);
    }

    function _valid(bytes32 qid, uint256 v) internal view returns (bool) {
        return rc.isProposedAnswerValid(qid, _b(v));
    }

    /// Plain-English restatement of the validation spec, used as an independent oracle.
    function _expected(bytes32 answer, AnswerType at, uint256 oc, bool tooSoon) internal pure returns (bool) {
        if (answer == INVALID) return true;
        if (answer == TOO_SOON) return tooSoon;
        uint256 a = uint256(answer);
        if (at == AnswerType.Bool) return a <= 1;
        if (at == AnswerType.Assertion) return a == 1;
        if (at == AnswerType.SingleSelect) return a < oc;
        if (at == AnswerType.MultipleSelect) return (a >> oc) == 0;
        return true; // Uint / Datetime / Hash accept any (non-sentinel) value
    }

    // ----- properties -----

    /// For every configured question and any fuzzed answer, the contract agrees with the spec oracle,
    /// and any accepted substantive select-answer sits strictly below the sentinel space.
    function testFuzz_validation_matches_spec(bytes32 answer) public view {
        for (uint256 i = 0; i < qids.length; i++) {
            bool got = rc.isProposedAnswerValid(qids[i], answer);
            assertEq(got, _expected(answer, types[i], outcomeCounts[i], tooSoons[i]), "validation vs spec");

            bool isSelect = types[i] == AnswerType.SingleSelect || types[i] == AnswerType.MultipleSelect;
            if (got && answer != INVALID && answer != TOO_SOON && isSelect) {
                assertLt(uint256(answer), uint256(TOO_SOON), "V: no substantive/sentinel collision");
            }
        }
    }

    /// INVALID is always accepted; ANSWERED_TOO_SOON is accepted iff the template opts in. (Fuzzing almost
    /// never hits the exact sentinel values, so pin them explicitly.)
    function test_sentinels_handled() public view {
        for (uint256 i = 0; i < qids.length; i++) {
            assertTrue(rc.isProposedAnswerValid(qids[i], INVALID), "INVALID always valid");
            assertEq(rc.isProposedAnswerValid(qids[i], TOO_SOON), tooSoons[i], "too-soon gated by template");
        }
    }

    // ----- concrete boundary cases (the exact edges the fuzzer rarely hits) -----

    function test_bool_boundaries() public view {
        assertTrue(_valid(qBool, 0), "0 ok");
        assertTrue(_valid(qBool, 1), "1 ok");
        assertFalse(_valid(qBool, 2), "2 rejected");
    }

    function test_assertion_boundaries() public view {
        assertTrue(_valid(qAssertion, 1), "1 ok");
        assertFalse(_valid(qAssertion, 0), "0 rejected");
        assertFalse(_valid(qAssertion, 2), "2 rejected");
    }

    function test_singleselect_boundaries() public view {
        assertTrue(_valid(qSingle5, 0), "first index ok");
        assertTrue(_valid(qSingle5, 4), "last index ok");
        assertFalse(_valid(qSingle5, 5), "== outcomeCount rejected");
        // the max-outcome question: last valid index, and no sentinel collision at the cap
        assertTrue(_valid(qSingle250, 249), "index 249 ok");
        assertFalse(_valid(qSingle250, 250), "index 250 rejected");
    }

    function test_multiselect_boundaries() public view {
        assertTrue(_valid(qMulti5, 0), "empty mask ok");
        assertTrue(_valid(qMulti5, (1 << 5) - 1), "all 5 bits ok"); // 0b11111
        assertFalse(_valid(qMulti5, 1 << 5), "bit 5 (>= outcomeCount) rejected");
    }

    /// The crux of the MAX_SELECT_OUTCOMES = 250 cap: the largest valid 250-bit mask is still strictly
    /// below the sentinel space, and setting bit 250 is rejected -- so no mask can reach a sentinel.
    function test_multiselect_cap_no_sentinel_collision() public view {
        uint256 fullMask = (uint256(1) << 250) - 1; // all 250 bits set
        assertTrue(_valid(qMulti250, fullMask), "full 250-bit mask accepted");
        assertLt(fullMask, uint256(TOO_SOON), "full mask strictly below sentinels");
        assertFalse(_valid(qMulti250, uint256(1) << 250), "bit 250 rejected");
    }

    // ----- targeted fuzz into the accept region (so the accept path is actually exercised) -----

    function testFuzz_singleselect_accepts_in_range(uint256 idx) public view {
        idx = bound(idx, 0, 249);
        assertTrue(_valid(qSingle250, idx), "in-range index accepted");
        assertLt(idx, uint256(TOO_SOON), "accepted index below sentinels");
    }

    function testFuzz_multiselect_accepts_masks_in_range(uint256 mask) public view {
        mask = mask & ((uint256(1) << 250) - 1); // keep only the 250 valid bits
        assertTrue(_valid(qMulti250, mask), "in-range mask accepted");
        assertLt(mask, uint256(TOO_SOON), "accepted mask below sentinels");
    }

    function testFuzz_multiselect_rejects_out_of_range_bit(uint256 mask, uint256 hiBit) public view {
        hiBit = bound(hiBit, 250, 255);
        mask = (mask & ((uint256(1) << 250) - 1)) | (uint256(1) << hiBit); // force a bit at/above 250
        assertFalse(_valid(qMulti250, mask), "a bit at/above outcomeCount makes the mask invalid");
    }
}
