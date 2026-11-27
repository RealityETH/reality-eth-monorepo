// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {RealityETHStd} from "./StdSetup.t.sol";

/// Ported from tests/python/test.py — bond claiming (payout accounting).
contract BondClaimTest is RealityETHStd {
    modifier onlyCommitReveal() {
        if (!commitRevealSupported) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _claim(bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) internal {
        rc.claimWinnings(question_id, hs, ad, bo, an);
    }

    function test_bond_claim_same_person_repeating_self() public {
        address sdr = makeAddr("sdr");
        _submit(question_id, 1001, 0, 20, sdr);
        _submit(question_id, 1001, 20, 40, sdr);
        _submit(question_id, 1001, 40, 80, sdr);
        _submit(question_id, 1001, 80, 160, sdr);
        _submit(question_id, 1001, 160, 320, sdr);
        _submit(question_id, 1001, 320, 640, sdr);
        _advanceClock(33);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(sdr), 640 + _subFee(320) + _subFee(160) + _subFee(80) + _subFee(40) + _subFee(20) + 1000);
    }

    // F-1 (V4_SPEC_AND_INVARIANTS.md §6): the bond-claim fee docked from the non-final bonds is
    // credited to the treasury, not lost. Only the v4 core redirects to a treasury (older versions
    // burn it), so this is a v4-only check.
    function test_claim_fee_conserved_to_treasury() public {
        if (versionNum != 40) {
            vm.skip(true);
            return;
        }
        address sdr = makeAddr("sdr");
        _submit(question_id, 1001, 0, 20, sdr);
        _submit(question_id, 1001, 20, 40, sdr);
        _submit(question_id, 1001, 40, 80, sdr);
        _submit(question_id, 1001, 80, 160, sdr);
        _submit(question_id, 1001, 160, 320, sdr);
        _submit(question_id, 1001, 320, 640, sdr);
        _advanceClock(33);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        // Every bond plus the question's bounty ends up split between the claimant and the treasury;
        // the 2.5% docked from the non-final bonds is conserved, not burned.
        uint256 totalBonds = 20 + 40 + 80 + 160 + 320 + 640;
        uint256 bounty = 1000;
        assertEq(
            rc.balanceOf(sdr) + rc.balanceOf(TREASURY), totalBonds + bounty, "F-1: claim fee conserved to treasury"
        );
        assertGt(rc.balanceOf(TREASURY), 0, "treasury actually received the docked fee");
    }

    function test_bond_claim_same_person_contradicting_self() public {
        address k3 = makeAddr("k3");
        _submit(question_id, 1001, 0, 20, k3);
        _submit(question_id, 1002, 20, 40, k3);
        _submit(question_id, 1001, 40, 80, k3);
        _submit(question_id, 1004, 80, 160, k3);
        _submit(question_id, 1003, 160, 320, k3);
        _submit(question_id, 1001, 320, 640, k3);
        _advanceClock(33);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k3), 640 + _subFee(320) + _subFee(160) + _subFee(80) + _subFee(40) + _subFee(20) + 1000);
    }

    function test_bond_claim_arbitration_existing_none() public {
        uint256 fee = arb.getDisputeFee(question_id);
        vm.expectRevert(); // no answer yet => arbitration request fails
        arb.requestArbitration{value: fee}(question_id, 0);
    }

    function test_bond_claim_arbitration_existing_final() public {
        address k3 = makeAddr("k3");
        address k4 = makeAddr("k4");
        _submit(question_id, 1001, 0, 2, k4);
        _submit(question_id, 1002, 2, 4, k3);
        _submit(question_id, 1002, 4, 8, k3);
        _submit(question_id, 1001, 8, 16, k4);

        uint256 fee = arb.getDisputeFee(question_id);
        arb.requestArbitration{value: fee}(question_id, 0);

        bytes32 histHash = _histHash(question_id);
        arb.submitAnswerByArbitrator(question_id, _answer(1001), k4);

        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) =
            _buildClaim(histHash, 0, _answer(1001), k4);
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k4), 16 + 8 + 4 + 2 + 1000);
    }

    function test_bond_claim_split_over_transactions() public {
        address k4 = makeAddr("k4");
        _submit(question_id, 1001, 0, 2, k4);
        _submit(question_id, 1002, 2, 4, k4);
        _submit(question_id, 1002, 4, 8, k4);
        _submit(question_id, 1001, 8, 16, k4);
        _advanceClock(33);

        (bytes32[] memory h1, address[] memory a1, uint256[] memory b1, bytes32[] memory an1) = _claimSlice(0, 2);
        _claim(h1, a1, b1, an1);
        assertEq(rc.balanceOf(k4), 16 + 1000);

        (bytes32[] memory h2, address[] memory a2, uint256[] memory b2, bytes32[] memory an2) = _claimSlice(2, 4);
        _claim(h2, a2, b2, an2);
        assertEq(rc.balanceOf(k4), 16 + 8 + 4 + 2 + 1000);
    }

    function test_bond_claim_after_reveal_fail() public onlyCommitReveal {
        address k3 = makeAddr("k3");
        address k4 = makeAddr("k4");
        address k5 = makeAddr("k5");
        address k6 = makeAddr("k6");

        _submit(question_id, 1002, 0, 1, k3);
        _submit(question_id, 1001, 1, 2, k5);
        _submit(question_id, 1003, 2, 4, k4);
        _submit(question_id, 1002, 4, 8, k6);
        _submitCommit(question_id, 1004, 8, 16, k5); // never revealed
        _submitCommit(question_id, 1002, 16, 32, k4); // never revealed

        _advanceClock(33);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k6), 32 + 16 + 8 + 4 + 2 - 1 + 1000);
        assertEq(rc.balanceOf(k3), 1 + 1);
    }

    function test_bond_claim_split_over_transactions_payee_later() public {
        address k2 = makeAddr("k2");
        address k3 = makeAddr("k3");
        address k4 = makeAddr("k4");
        address k5 = makeAddr("k5");
        address k6 = makeAddr("k6");

        _submit(question_id, 1002, 0, 1, k3);
        _submit(question_id, 1001, 1, 2, k5);
        _submit(question_id, 1003, 2, 4, k4);
        _submit(question_id, 1002, 4, 8, k6);
        _submit(question_id, 1004, 8, 16, k5);
        _submit(question_id, 1002, 16, 32, k2);
        _advanceClock(33);

        (bytes32[] memory h1, address[] memory a1, uint256[] memory b1, bytes32[] memory an1) = _claimSlice(0, 2);
        _claim(h1, a1, b1, an1);
        (bytes32[] memory h2, address[] memory a2, uint256[] memory b2, bytes32[] memory an2) = _claimSlice(2, 6);
        _claim(h2, a2, b2, an2);

        assertEq(rc.balanceOf(k2), 32 + 16 - 8 + 1000);
        assertEq(rc.balanceOf(k6), 8 + 8 + 4 + 2 - 1);
        assertEq(rc.balanceOf(k3), 1 + 1);
    }

    function test_bond_claim_split_over_transactions_payee_later_unrevealed_commit() public onlyCommitReveal {
        address k3 = makeAddr("k3");
        address k4 = makeAddr("k4");
        address k5 = makeAddr("k5");
        address k6 = makeAddr("k6");

        _submit(question_id, 1002, 0, 1, k3);
        _submit(question_id, 1001, 1, 2, k5);
        _submit(question_id, 1003, 2, 4, k4);
        _submit(question_id, 1002, 4, 8, k6);
        _submitCommit(question_id, 1004, 8, 16, k5); // never revealed
        _submitCommit(question_id, 1002, 16, 32, k4); // never revealed
        _advanceClock(33);

        (bytes32[] memory h1, address[] memory a1, uint256[] memory b1, bytes32[] memory an1) = _claimSlice(0, 2);
        _claim(h1, a1, b1, an1);
        (bytes32[] memory h2, address[] memory a2, uint256[] memory b2, bytes32[] memory an2) = _claimSlice(2, 6);
        _claim(h2, a2, b2, an2);

        assertEq(rc.balanceOf(k6), 32 + 16 + 8 + 4 + 2 - 1 + 1000);
        assertEq(rc.balanceOf(k3), 1 + 1);
    }

    // v4 credits the 2.5% bond-claim fee to the treasury rather than burning it in the contract.
    function test_bond_claim_fee_goes_to_treasury() public {
        if (versionNum < 40) {
            vm.skip(true); // treasury redirect is a v4 feature
            return;
        }
        address sdr = makeAddr("sdrT");
        _submit(question_id, 1001, 0, 2000, sdr);
        _submit(question_id, 1001, 2000, 4000, sdr);
        _submit(question_id, 1001, 4000, 8000, sdr);
        _advanceClock(33);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        // the fee taken from each non-final bond (2000, 4000) goes to the treasury; 8000 (final) is untouched
        uint256 toTreasury = (2000 - _subFee(2000)) + (4000 - _subFee(4000));
        assertEq(toTreasury, 150, "sanity: 50 + 100");
        assertEq(rc.balanceOf(TREASURY), toTreasury, "bond-claim fee credited to the treasury");
    }

    function test_simple_bond_claim() public {
        address k0 = makeAddr("k0s");
        _submit(question_id, 12345, 0, 3, k0);
        _advanceClock(33);
        assertEq(uint256(rc.getFinalAnswer(question_id)), 12345);
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k0), 3 + 1000, "winner gets their bond back plus the bounty");
    }

    function test_bond_claim_arbitration_existing_not_final() public {
        address k3 = makeAddr("k3");
        address k4 = makeAddr("k4");
        _submit(question_id, 1001, 0, 2, k4);
        _submit(question_id, 1002, 2, 4, k3);
        _submit(question_id, 1002, 4, 8, k3);
        _submit(question_id, 1001, 8, 16, k4);

        uint256 fee = arb.getDisputeFee(question_id);
        arb.requestArbitration{value: fee}(question_id, 0);

        bytes32 histHash = _histHash(question_id);
        arb.submitAnswerByArbitrator(question_id, _answer(1002), k3);

        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) =
            _buildClaim(histHash, 0, _answer(1002), k3);
        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k3), 16 + 8 + 4 + 2 + 1000);
    }

    function test_bonds() public {
        address k0 = makeAddr("k0b");
        address k3 = makeAddr("k3b");
        address k4 = makeAddr("k4b");
        address k5 = makeAddr("k5b");

        assertEq(rc.balanceOf(k4), 0);

        _submitRevert(question_id, 12345, 0, 0); // first answer with bond 0 fails

        _submit(question_id, 12345, 0, 1, k0);

        _submitRevert(question_id, 10001, 0, 1); // must increase the bond

        _submit(question_id, 10001, 0, 2, k3);
        _submit(question_id, 10002, 0, 4, k4); // the eventual winning answer

        _submitRevert(question_id, 10003, 0, 7); // must at least double (7 < 8)
        _submitRevert(question_id, 10004, 0, 0); // can't drop back to zero

        _submit(question_id, 10005, 0, 11, k3);
        _submit(question_id, 10002, 11, 22, k5);

        assertFalse(rc.isFinalized(question_id));

        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        vm.expectRevert(); // can't claim before finalization
        rc.claimWinnings(question_id, hs, ad, bo, an);

        _advanceClock(33);
        assertEq(uint256(rc.getFinalAnswer(question_id)), 10002);

        _claim(hs, ad, bo, an);
        assertEq(rc.balanceOf(k4), 4 + 4 + 1 + 2, "first right answerer: double bond + earlier bonds");
        assertEq(rc.balanceOf(k5), 22 + 11 - 4 + 1000, "final answerer: bounty + bond + taken bonds - lower right bond");
        assertEq(rc.balanceOf(k3), 0, "wrong answerers get nothing");

        uint256 beforeBal = _extBalance(k5);
        vm.prank(k5);
        rc.withdraw();
        assertEq(_extBalance(k5), beforeBal + (22 + 11 - 4 + 1000));
        assertEq(rc.balanceOf(k5), 0);
    }

    function test_bond_bulk_withdrawal_other_user() public {
        address k3 = makeAddr("k3");
        address k5 = makeAddr("k5");
        _submit(question_id, 1001, 0, 2, k3);
        _submit(question_id, 1001, 2, 4, k3);
        _submit(question_id, 1001, 4, 8, k3);
        _submit(question_id, 1001, 8, 16, k3);
        _submit(question_id, 1001, 16, 32, k3);
        _submit(question_id, 1001, 32, 64, k3);
        uint256 claimable = 64 + _subFee(32) + _subFee(16) + _subFee(8) + _subFee(4) + _subFee(2) + 1000;

        _advanceClock(33);
        assertEq(rc.balanceOf(k3), 0);

        // an unconnected user does the claim: funds are left in the contract for k3
        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        bytes32[] memory qids = new bytes32[](1);
        qids[0] = question_id;
        uint256[] memory lengths = new uint256[](1);
        lengths[0] = 6;
        vm.prank(k5);
        rc.claimMultipleAndWithdrawBalance(qids, lengths, hs, ad, bo, an);

        assertEq(rc.balanceOf(k3), claimable);
    }

    function test_withdrawal() public {
        address k5 = makeAddr("k5w");
        _submit(question_id, 12345, 0, 100, k5);
        _advanceClock(33);

        (bytes32[] memory hs, address[] memory ad, uint256[] memory bo, bytes32[] memory an) = _buildClaimNoArb();
        vm.prank(k5);
        rc.claimWinnings(question_id, hs, ad, bo, an);
        assertEq(rc.balanceOf(k5), 1100);

        uint256 beforeBal = _extBalance(k5);
        vm.prank(k5);
        rc.withdraw();
        assertEq(rc.balanceOf(k5), 0);
        assertEq(_extBalance(k5), beforeBal + 1100);
    }

    function test_submit_answer_for_withdrawal() public {
        if (!answererAssignmentSupported) {
            vm.skip(true); // submitAnswerFor added in 2.1
            return;
        }
        // submitAnswerFor with a null answerer must revert (rest of the Python
        // test is dead code after an early return).
        _submitForRevert(question_id, 12345, 0, address(0), 100);
    }
}
