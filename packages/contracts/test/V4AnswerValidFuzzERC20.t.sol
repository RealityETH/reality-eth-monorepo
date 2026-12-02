// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_ERC20_v4_0} from "../src/RealityETH_ERC20-4.0.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// ERC20 twin of V4AnswerValidFuzz.t.sol. Answer validation is identical across the two cores (kept in
/// lockstep), so the same V-invariant properties run against the ERC20 core's real isProposedAnswerValid.
contract V4AnswerValidFuzzERC20Test is Test {
    RealityETH_ERC20_v4_0 internal rc;
    MockERC20 internal token;
    address internal arb = address(0xA4B);
    uint32 internal constant TIMEOUT = 30;

    bytes32 internal constant INVALID = bytes32(type(uint256).max);
    bytes32 internal constant TOO_SOON = bytes32(type(uint256).max - 1);
    uint16 internal constant MAX_SELECT_OUTCOMES = 250;

    bytes32[] internal qids;
    AnswerType[] internal types;
    uint256[] internal outcomeCounts;
    bool[] internal tooSoons;

    bytes32 internal qBool;
    bytes32 internal qAssertion;
    bytes32 internal qSingle5;
    bytes32 internal qSingle250;
    bytes32 internal qMulti5;
    bytes32 internal qMulti250;

    function setUp() public {
        token = new MockERC20();
        rc = new RealityETH_ERC20_v4_0(IERC20(address(token)), address(0));
        token.mint(address(this), 1_000_000 ether);
        token.approve(address(rc), type(uint256).max);

        qBool = _register(AnswerType.Bool, false, 0);
        _register(AnswerType.Bool, true, 0);
        _register(AnswerType.Assertion, true, 0);
        qAssertion = _register(AnswerType.Assertion, false, 0);
        qSingle5 = _register(AnswerType.SingleSelect, false, 5);
        qSingle250 = _register(AnswerType.SingleSelect, true, MAX_SELECT_OUTCOMES);
        qMulti5 = _register(AnswerType.MultipleSelect, false, 5);
        qMulti250 = _register(AnswerType.MultipleSelect, true, MAX_SELECT_OUTCOMES);
        _register(AnswerType.Uint, false, 0);
    }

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
        t.titleParts = _one("");
        t.outcomes = _outcomes(nOutcomes);
        uint256 id = rc.createTemplate(t);
        qid = rc.askQuestionERC20(AskQuestionArgs(id, _one("Q"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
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

    function _expected(bytes32 answer, AnswerType at, uint256 oc, bool tooSoon) internal pure returns (bool) {
        if (answer == INVALID) return true;
        if (answer == TOO_SOON) return tooSoon;
        uint256 a = uint256(answer);
        if (at == AnswerType.Bool) return a <= 1;
        if (at == AnswerType.Assertion) return a == 1;
        if (at == AnswerType.SingleSelect) return a < oc;
        if (at == AnswerType.MultipleSelect) return (a >> oc) == 0;
        return true;
    }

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

    function test_sentinels_handled() public view {
        for (uint256 i = 0; i < qids.length; i++) {
            assertTrue(rc.isProposedAnswerValid(qids[i], INVALID), "INVALID always valid");
            assertEq(rc.isProposedAnswerValid(qids[i], TOO_SOON), tooSoons[i], "too-soon gated by template");
        }
    }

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
        assertTrue(_valid(qSingle250, 249), "index 249 ok");
        assertFalse(_valid(qSingle250, 250), "index 250 rejected");
    }

    function test_multiselect_boundaries() public view {
        assertTrue(_valid(qMulti5, 0), "empty mask ok");
        assertTrue(_valid(qMulti5, (1 << 5) - 1), "all 5 bits ok");
        assertFalse(_valid(qMulti5, 1 << 5), "bit 5 rejected");
    }

    function test_multiselect_cap_no_sentinel_collision() public view {
        uint256 fullMask = (uint256(1) << 250) - 1;
        assertTrue(_valid(qMulti250, fullMask), "full 250-bit mask accepted");
        assertLt(fullMask, uint256(TOO_SOON), "full mask strictly below sentinels");
        assertFalse(_valid(qMulti250, uint256(1) << 250), "bit 250 rejected");
    }

    function testFuzz_singleselect_accepts_in_range(uint256 idx) public view {
        idx = bound(idx, 0, 249);
        assertTrue(_valid(qSingle250, idx), "in-range index accepted");
        assertLt(idx, uint256(TOO_SOON), "accepted index below sentinels");
    }

    function testFuzz_multiselect_accepts_masks_in_range(uint256 mask) public view {
        mask = mask & ((uint256(1) << 250) - 1);
        assertTrue(_valid(qMulti250, mask), "in-range mask accepted");
        assertLt(mask, uint256(TOO_SOON), "accepted mask below sentinels");
    }

    function testFuzz_multiselect_rejects_out_of_range_bit(uint256 mask, uint256 hiBit) public view {
        hiBit = bound(hiBit, 250, 255);
        mask = (mask & ((uint256(1) << 250) - 1)) | (uint256(1) << hiBit);
        assertFalse(_valid(qMulti250, mask), "a bit at/above outcomeCount makes the mask invalid");
    }
}
