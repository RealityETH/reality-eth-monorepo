// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_v4_0} from "../src/RealityETH-4.0.sol";
import {AnswerType, Template, BondTier, AskQuestionArgs} from "../src/RealityETHTypes.sol";

/// Stateful invariant test for value conservation on the ETH core
/// (see V4_SPEC_AND_INVARIANTS.md §9 G-1, §6 F-2). A handler drives random
/// ask / answer / fund / withdraw sequences across several actors; every successful
/// deposit/withdrawal is tracked in ghost totals.
///
/// Scope note (first pass): claim/finalize is not exercised (time does not advance between
/// handler calls), so the bond-claim fee path (F-1) is covered by the existing BondClaim tests,
/// not here. Conservation of all ask/answer/fund/withdraw flows — including the per-tier fee that
/// stays in the contract as a credited balance — is covered.
contract ConservationHandler is Test {
    RealityETH_v4_0 public rc;
    address internal constant ARB = address(0xA4B);
    uint256 internal constant MIN_BOND = 1000;
    uint256 internal constant CAP = 1e24;

    uint256 public plainTid;
    uint256 public tieredTid;
    bytes32[] public qids;
    address[4] public actors;

    uint256 public ghostIn; // total ETH successfully sent into rc
    uint256 public ghostOut; // total ETH successfully withdrawn from rc

    constructor(RealityETH_v4_0 _rc) {
        rc = _rc;
        for (uint256 i = 0; i < 4; i++) {
            actors[i] = address(uint160(0xA000 + i));
            vm.deal(actors[i], 1e30);
        }
        plainTid = rc.createTemplate(_uintTemplate());
        tieredTid = rc.createTemplate(_uintTemplate(), _tiers());
    }

    function ask(uint256 actorSeed, uint96 bounty, bool tiered) external {
        address a = actors[actorSeed % 4];
        uint256 b = bound(uint256(bounty), 0, CAP);
        if (b > a.balance) return;
        uint256 tid = tiered ? tieredTid : plainTid;
        vm.prank(a);
        try rc.askQuestion{value: b}(AskQuestionArgs(tid, _one("Q"), _none(), "", "", "", ARB, 30, 0, 0, 0)) returns (
            bytes32 qid
        ) {
            ghostIn += b;
            qids.push(qid);
        } catch {}
    }

    function answer(uint256 qSeed, uint256 actorSeed) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 4];
        uint256 cur = rc.questions(qid).bond;
        uint256 targetBond = cur == 0 ? MIN_BOND : cur * 2;
        if (targetBond > CAP) return;
        // Send 2x the target bond: ample headroom to satisfy the bond rules even after a tier fee
        // (feePct <= 100 => derived bond >= value/2 >= targetBond).
        uint256 value = targetBond * 2;
        if (value > a.balance) return;
        vm.prank(a);
        try rc.submitAnswer{value: value}(qid, bytes32(uint256(1)), 0) {
            ghostIn += value;
        } catch {}
    }

    function fund(uint256 qSeed, uint256 actorSeed, uint96 amt) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 4];
        uint256 v = bound(uint256(amt), 0, CAP);
        if (v > a.balance) return;
        vm.prank(a);
        try rc.fundAnswerBounty{value: v}(qid) {
            ghostIn += v;
        } catch {}
    }

    function withdraw(uint256 actorSeed) external {
        address a = actors[actorSeed % 4];
        uint256 amt = rc.balanceOf(a);
        vm.prank(a);
        try rc.withdraw() {
            ghostOut += amt;
        } catch {}
    }

    function withdrawArb() external {
        uint256 amt = rc.balanceOf(ARB);
        vm.prank(ARB);
        try rc.withdraw() {
            ghostOut += amt;
        } catch {}
    }

    function ledgerBalance() external view returns (uint256 s) {
        for (uint256 i = 0; i < 4; i++) {
            s += rc.balanceOf(actors[i]);
        }
        s += rc.balanceOf(ARB);
    }

    function _one(string memory str) internal pure returns (string[] memory a) {
        a = new string[](1);
        a[0] = str;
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

    function _tiers() internal pure returns (BondTier[] memory c) {
        c = new BondTier[](2);
        c[0] = BondTier(200, 200, 10);
        c[1] = BondTier(400, 300, 20);
    }
}

contract V4ConservationTest is Test {
    RealityETH_v4_0 internal rc;
    ConservationHandler internal handler;

    function setUp() public {
        rc = new RealityETH_v4_0(address(0)); // treasury 0x0: any burned fee stays in the contract
        handler = new ConservationHandler(rc);
        targetContract(address(handler));
    }

    // G-1: the contract neither creates nor loses ETH — its balance is exactly what went in
    // minus what came out.
    function invariant_value_conservation() public view {
        assertEq(address(rc).balance, handler.ghostIn() - handler.ghostOut(), "G-1: ETH conserved");
    }

    // The withdrawable ledger never promises more than the contract actually holds (locked bonds
    // and bounties are held on top of it).
    function invariant_ledger_solvent() public view {
        assertLe(handler.ledgerBalance(), address(rc).balance, "ledger never exceeds contract balance");
    }

    // Sanity: the handler's operations really move funds, so the invariants above are not passing
    // vacuously on an empty contract.
    function test_handler_deposits_and_conserves() public {
        handler.ask(0, uint96(10 ether), false);
        handler.answer(0, 0);
        handler.fund(0, 1, uint96(1 ether));
        handler.withdrawArb();
        assertGt(handler.ghostIn(), 10 ether, "handler actually deposited");
        assertEq(address(rc).balance, handler.ghostIn() - handler.ghostOut(), "conserved after real ops");
        assertLe(handler.ledgerBalance(), address(rc).balance, "solvent after real ops");
    }
}
