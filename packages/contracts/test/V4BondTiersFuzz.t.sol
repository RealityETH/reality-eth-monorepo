// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_v4_0} from "../src/RealityETH-4.0.sol";
import {AnswerType, Template, BondTier, AskQuestionArgs} from "../src/RealityETHTypes.sol";

/// Property/fuzz tests for the bond-tier split math (see V4_SPEC_AND_INVARIANTS.md §4).
/// Exercises getBondSettingsForValue / getAnswerFeeForBond (pure views over _applyBondTiers)
/// across fuzzed values on a question with a known tier schedule.
contract V4BondTiersFuzzTest is Test {
    RealityETH_v4_0 internal rc;
    address internal arb = address(0xA4B);
    uint32 internal constant TIMEOUT = 30;
    uint256 internal constant MIN_BOND = 1000;
    // value*10000 and threshold*(100+fee) must not overflow; this cap leaves ample headroom.
    uint256 internal constant VALUE_CAP = 1e30;

    bytes32 internal qid;

    function setUp() public {
        rc = new RealityETH_v4_0(address(0));
        vm.deal(address(this), type(uint128).max);
        uint256 id = rc.createTemplate(_uintTemplate(), _bondTiers());
        qid = rc.askQuestion(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0));
    }

    function _one(string memory s) internal pure returns (string[] memory a) {
        a = new string[](1);
        a[0] = s;
    }

    function _none() internal pure returns (string[] memory) {
        return new string[](0);
    }

    function _uintTemplate() internal pure returns (Template memory) {
        return Template(
            AnswerType.Uint,
            0,
            false,
            false,
            false,
            false,
            false,
            true,
            address(0),
            MIN_BOND,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
    }

    // 200% -> timeout x2, +10% fee; 400% -> timeout x3, +20% fee.
    function _bondTiers() internal pure returns (BondTier[] memory c) {
        c = new BondTier[](2);
        c[0] = BondTier(200, 200, 10);
        c[1] = BondTier(400, 300, 20);
    }

    // B-1 (exact split) + B-4 (fee <= bond): for any value the split loses nothing and the fee
    // never exceeds the bond it is charged on.
    function testFuzz_split_exact_and_fee_le_bond(uint256 value) public view {
        value = bound(value, 0, VALUE_CAP);
        (uint256 bond, uint256 fee,,) = rc.getBondSettingsForValue(qid, value);
        assertEq(bond + fee, value, "B-1: bond + fee == value");
        assertLe(fee, bond, "B-4: fee <= bond");
    }

    // B-5 (timeout bounds): multiplier >= 100 and effective timeout in [base, 365 days].
    function testFuzz_timeout_bounds(uint256 value) public view {
        value = bound(value, 1, VALUE_CAP);
        (,, uint256 timeoutPct, uint32 eff) = rc.getBondSettingsForValue(qid, value);
        assertGe(timeoutPct, 100, "B-5: timeoutPct >= 100");
        assertGe(uint256(eff), TIMEOUT, "B-5: effectiveTimeout >= base");
        assertLe(uint256(eff), 365 days, "B-5: effectiveTimeout <= 365 days");
    }

    // B-3 (monotone bond): the recorded bond never decreases as the value sent increases.
    function testFuzz_bond_monotonic(uint256 v1, uint256 v2) public view {
        v1 = bound(v1, 0, VALUE_CAP);
        v2 = bound(v2, 0, VALUE_CAP);
        if (v1 > v2) (v1, v2) = (v2, v1);
        (uint256 b1,,,) = rc.getBondSettingsForValue(qid, v1);
        (uint256 b2,,,) = rc.getBondSettingsForValue(qid, v2);
        assertLe(b1, b2, "B-3: bond is monotonic non-decreasing in value");
    }

    // B-9 (inverse consistency): posting targetBond + getAnswerFeeForBond(targetBond) records a bond
    // equal to targetBond, up to integer-division rounding.
    function testFuzz_fee_for_bond_inverse(uint256 targetBond) public view {
        targetBond = bound(targetBond, MIN_BOND, 1e28);
        uint256 fee = rc.getAnswerFeeForBond(qid, targetBond);
        (uint256 bond,,,) = rc.getBondSettingsForValue(qid, targetBond + fee);
        assertApproxEqAbs(bond, targetBond, 1, "B-9: fee-for-bond is a consistent inverse");
    }
}
