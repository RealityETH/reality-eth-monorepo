// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_ERC20_v4_0} from "../src/RealityETH_ERC20-4.0.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IRealityETHErrors} from "../src/interfaces/IRealityETHErrors.sol";
import {AnswerType, Template, BondTier, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// Bond-tier tests for the ERC20 core (mirrors V4BondTiers.t.sol). `tokens` is the total value sent;
/// the bond and the extra arbitrator fee are derived from it.
contract V4BondTiersERC20Test is Test {
    RealityETH_ERC20_v4_0 internal rc;
    MockERC20 internal token;
    address internal arb = address(0xA4B);
    uint32 internal constant TIMEOUT = 30;
    uint256 internal constant MIN_BOND = 1000;

    function setUp() public {
        token = new MockERC20();
        rc = new RealityETH_ERC20_v4_0(IERC20(address(token)), address(0));
        token.mint(address(this), 1_000_000 ether);
        token.approve(address(rc), type(uint256).max);
    }

    function _one(string memory s) internal pure returns (string[] memory a) {
        a = new string[](1);
        a[0] = s;
    }

    function _none() internal pure returns (string[] memory) {
        return new string[](0);
    }

    function _uintTemplate(uint256 minBond) internal pure returns (Template memory) {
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
            minBond,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
    }

    // at 200% of minBond -> timeout x2, +10% fee; at 400% -> timeout x3, +20% fee
    function _bondTiers() internal pure returns (BondTier[] memory c) {
        c = new BondTier[](2);
        c[0] = BondTier(200, 200, 10);
        c[1] = BondTier(400, 300, 20);
    }

    function test_bond_tiers_scale_timeout_and_fee() public {
        uint256 id = rc.createTemplate(_uintTemplate(MIN_BOND), _bondTiers());
        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
        uint256 t0 = block.timestamp;

        rc.submitAnswerERC20(qid, bytes32(uint256(42)), 0, MIN_BOND); // 100% -> base
        assertEq(rc.questions(qid).bond, MIN_BOND, "bond == value at base");
        assertEq(uint256(rc.questions(qid).finalizeTs), t0 + TIMEOUT, "base timeout");
        assertEq(rc.balanceOf(arb), 0, "no fee at base");

        rc.submitAnswerERC20(qid, bytes32(uint256(43)), 0, 2200); // 220% -> (200,200,10)
        assertEq(rc.questions(qid).bond, 2000, "derived bond = value*100/(100+fee)");
        assertEq(rc.balanceOf(arb), 200, "fee credited to arbitrator");
        assertEq(uint256(rc.questions(qid).finalizeTs), t0 + TIMEOUT * 2, "timeout x2");

        rc.submitAnswerERC20(qid, bytes32(uint256(44)), 0, 4800); // 480% -> (400,300,20)
        assertEq(rc.questions(qid).bond, 4000, "derived bond at tier 2");
        assertEq(rc.balanceOf(arb), 200 + 800, "cumulative fees");
        assertEq(uint256(rc.questions(qid).finalizeTs), t0 + TIMEOUT * 3, "timeout x3");
    }

    function test_no_bond_tiers_unchanged() public {
        uint256 id = rc.createTemplate(_uintTemplate(MIN_BOND));
        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
        uint256 t0 = block.timestamp;
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 5000);
        assertEq(rc.questions(qid).bond, 5000, "bond == value");
        assertEq(rc.balanceOf(arb), 0, "no fee");
        assertEq(uint256(rc.questions(qid).finalizeTs), t0 + TIMEOUT, "base timeout");
    }

    // Regression: the value getAnswerFeeForBond tells you to send must reconstruct to a bond that is
    // still valid, even when the fee has a rounding remainder and you target the exact minimum (2x).
    function test_getAnswerFeeForBond_roundtrips_at_minimum() public {
        uint256 id = rc.createTemplate(_uintTemplate(MIN_BOND), _bondTiers());
        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1001); // base tier, no fee
        assertEq(rc.questions(qid).bond, 1001, "first bond");

        uint256 targetBond = 2002; // exactly 2x the previous bond; crosses the 200% (+10% fee) tier
        uint256 fee = rc.getAnswerFeeForBond(qid, targetBond);
        assertEq(fee, 201, "fee rounded up (a floored 200 would reconstruct to 2001, one short)");

        // Sending one less than the getter says (the old floored value 2202) reconstructs to 2001 < 2002.
        vm.expectRevert(IRealityETHErrors.BondMustBeDoubleAtLeastPreviousBond.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(2)), 0, targetBond + fee - 1);

        (uint256 predicted,,,) = rc.getBondSettingsForValue(qid, targetBond + fee);
        assertEq(predicted, targetBond, "getBondSettingsForValue agrees with submission");
        rc.submitAnswerERC20(qid, bytes32(uint256(2)), 0, targetBond + fee);
        assertEq(rc.questions(qid).bond, targetBond, "getter-driven value credits the target bond");
    }

    // cancelArbitration must restore the current bond's tier-scaled timeout, not the base timeout.
    function test_cancelArbitration_restores_tier_timeout() public {
        uint256 id = rc.createTemplate(_uintTemplate(MIN_BOND), _bondTiers());
        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 2200); // 220% -> tier (200,200,10): bond 2000, timeout x2
        assertEq(rc.questions(qid).bond, 2000, "bond sits in the x2-timeout tier");

        vm.prank(arb);
        rc.notifyOfArbitrationRequest(qid, address(this), type(uint256).max);
        assertTrue(rc.isPendingArbitration(qid), "frozen pending arbitration");

        vm.warp(block.timestamp + 5);
        vm.prank(arb);
        rc.cancelArbitration(qid);

        assertFalse(rc.isPendingArbitration(qid), "no longer pending");
        assertEq(
            uint256(rc.questions(qid).finalizeTs),
            block.timestamp + uint256(TIMEOUT) * 2,
            "cancel restores the tier-scaled window"
        );
    }

    // ERC20 mirror of the floor-gap / cancelArbitration regression (see V4BondTiers.t.sol). minBond 3 with
    // a 150% threshold puts the tier boundary at bond 4.5, so a value whose floored bond lands under it is
    // demoted to the base tier, and cancel restores exactly the window granted at submit time.
    function test_cancelArbitration_window_consistent_at_floor_gap() public {
        BondTier[] memory tiers = new BondTier[](1);
        tiers[0] = BondTier(150, 200, 10);
        uint256 id = rc.createTemplate(_uintTemplate(3), tiers);
        bytes32 qid = rc.askQuestionERC20(AskQuestionArgs(id, _one("Q"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);

        (uint256 bond, uint256 fee, uint256 tp,) = rc.getBondSettingsForValue(qid, 5);
        assertEq(bond, 4, "gap value: bond clamped to (threshold-1)/100");
        assertEq(fee, 1, "excess over the lower-tier bond is the fee");
        assertEq(tp, 100, "demoted to the base-tier timeout");
        (,, uint256 tp6,) = rc.getBondSettingsForValue(qid, 6);
        assertEq(tp6, 200, "clears the threshold -> x2 tier");

        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 5);
        assertEq(rc.questions(qid).bond, 4, "demoted bond recorded");
        uint256 appliedWindow = uint256(rc.questions(qid).finalizeTs) - block.timestamp;

        vm.prank(arb);
        rc.notifyOfArbitrationRequest(qid, address(this), type(uint256).max);
        vm.warp(block.timestamp + 5);
        vm.prank(arb);
        rc.cancelArbitration(qid);
        uint256 restoredWindow = uint256(rc.questions(qid).finalizeTs) - block.timestamp;

        assertEq(restoredWindow, appliedWindow, "cancel restores exactly the window the bond earned");
    }

    // A template that fixes minBond to 0 while defining bond tiers could never be asked (bond tiers need
    // minBond > 0), so creation must reject it rather than leave a dead template.
    function test_create_rejects_bond_tiers_with_template_fixed_zero_minbond() public {
        Template memory dead = Template(
            AnswerType.Uint, 0, false, false, false, false, false, true, address(0), 0, _one(""), _none(), "", "", ""
        ); // minBondFromTemplate = true, minBond = 0
        vm.expectRevert(IRealityETHErrors.MinBondRequiredForBondTiers.selector);
        rc.createTemplate(dead, _bondTiers());

        Template memory ok = Template(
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
        rc.createTemplate(ok, _bondTiers());

        Template memory askerMin = Template(
            AnswerType.Uint, 0, false, false, false, false, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
        rc.createTemplate(askerMin, _bondTiers());
    }

    function test_bond_tiers_requires_minbond() public {
        // template with bond tiers but minBond left to the asker, who supplies 0
        Template memory t = Template(
            AnswerType.Uint, 0, false, false, false, false, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
        uint256 id = rc.createTemplate(t, _bondTiers());
        vm.expectRevert(IRealityETHErrors.MinBondRequiredForBondTiers.selector);
        rc.askQuestionERC20(AskQuestionArgs(id, _one("Price?"), _none(), "", "", "", arb, TIMEOUT, 0, 0, 0), 0);
    }

    function test_bond_tiers_validation_rejects_bad() public {
        BondTier[] memory bad = new BondTier[](1);
        bad[0] = BondTier(100, 100, 0); // first threshold must be > 100
        vm.expectRevert(IRealityETHErrors.BondTiersInvalid.selector);
        rc.createTemplate(_uintTemplate(MIN_BOND), bad);
    }
}
