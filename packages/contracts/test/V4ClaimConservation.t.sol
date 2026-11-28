// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_v4_0} from "../src/RealityETH-4.0.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";

/// Stateful value-conservation invariant that exercises the full question lifecycle INCLUDING
/// finalize + claim (see V4_SPEC_AND_INVARIANTS.md §9 G-1, §6 F-1). Unlike V4Conservation, this
/// handler tracks each question's answer history, warps past its finalize deadline, and claims —
/// so the claim accounting (bond redistribution + the 2.5% fee docking) is covered under fuzzing.
///
/// Conservation: claim is a purely internal redistribution (locked bonds -> winners' balances, fee
/// -> treasury), so the contract's ETH balance must always equal total deposited minus total
/// withdrawn, before and after claims.
contract ClaimConservationHandler is Test {
    RealityETH_v4_0 public rc;
    address internal constant ARB = address(0xA4B);
    uint256 internal constant MIN_BOND = 1000;
    uint256 internal constant CAP = 1e22;

    uint256 public tid; // plain Uint template (no tiers -> bond == value sent, simplest to track)
    uint256 public nonce;
    bytes32[] public qids;
    address[5] public actors;
    uint256 public ghostIn;
    uint256 public ghostOut;

    struct Ans {
        bytes32 hashBefore; // question history hash before this answer was added
        uint256 bond; // the recorded bond for this answer
        bytes32 answer;
        address answerer;
    }

    mapping(bytes32 => Ans[]) internal hist;
    mapping(bytes32 => bool) internal claimed;

    constructor(RealityETH_v4_0 _rc) {
        rc = _rc;
        for (uint256 i = 0; i < 5; i++) {
            actors[i] = address(uint160(0xC000 + i));
            vm.deal(actors[i], 1e28);
        }
        tid = rc.createTemplate(_uintTemplate());
    }

    function ask(uint256 actorSeed, uint96 bounty) external {
        address a = actors[actorSeed % 5];
        uint256 b = bound(uint256(bounty), 0, CAP);
        if (b > a.balance) return;
        vm.prank(a);
        try rc.askQuestion{value: b}(
            AskQuestionArgs(tid, _one("Q"), _none(), "", "", "", ARB, 30, 0, nonce++, 0)
        ) returns (
            bytes32 qid
        ) {
            ghostIn += b;
            qids.push(qid);
        } catch {}
    }

    function answer(uint256 qSeed, uint256 actorSeed) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 5];
        uint256 cur = rc.questions(qid).bond;
        uint256 targetBond = cur == 0 ? MIN_BOND : cur * 2;
        if (targetBond > CAP) return;
        uint256 value = targetBond * 2;
        if (value > a.balance) return;
        bytes32 ans = bytes32(uint256(1 + (actorSeed % 2))); // 1 or 2: contested or agreeing answers
        bytes32 beforeHash = rc.questions(qid).historyHash;
        vm.prank(a);
        try rc.submitAnswer{value: value}(qid, ans, 0) {
            ghostIn += value;
            hist[qid].push(Ans(beforeHash, rc.questions(qid).bond, ans, a));
        } catch {}
    }

    function fund(uint256 qSeed, uint256 actorSeed, uint96 amt) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 5];
        uint256 v = bound(uint256(amt), 0, CAP);
        if (v > a.balance) return;
        vm.prank(a);
        try rc.fundAnswerBounty{value: v}(qid) {
            ghostIn += v;
        } catch {}
    }

    // Warp past the question's finalize deadline and claim it, feeding back the tracked history
    // newest-first. Claim is internal, so it moves no ETH in or out.
    function finalizeAndClaim(uint256 qSeed) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        if (claimed[qid]) return;
        Ans[] storage h = hist[qid];
        if (h.length == 0) return;
        uint256 fin = uint256(rc.questions(qid).finalizeTs);
        if (fin == 0 || fin == type(uint32).max) return; // unanswered / unbounded
        if (block.timestamp <= fin) vm.warp(fin + 1); // forward only

        uint256 n = h.length;
        bytes32[] memory hs = new bytes32[](n);
        address[] memory ad = new address[](n);
        uint256[] memory bo = new uint256[](n);
        bytes32[] memory an = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 src = n - 1 - i; // newest answer first
            hs[i] = h[src].hashBefore;
            ad[i] = h[src].answerer;
            bo[i] = h[src].bond;
            an[i] = h[src].answer;
        }
        try rc.claimWinnings(qid, hs, ad, bo, an) {
            claimed[qid] = true;
        } catch {}
    }

    function withdraw(uint256 actorSeed) external {
        address a = actors[actorSeed % 5];
        uint256 amt = rc.balanceOf(a);
        vm.prank(a);
        try rc.withdraw() {
            ghostOut += amt;
        } catch {}
    }

    function ledgerBalance() external view returns (uint256 s) {
        for (uint256 i = 0; i < 5; i++) {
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
}

contract V4ClaimConservationTest is Test {
    RealityETH_v4_0 internal rc;
    ClaimConservationHandler internal handler;

    function setUp() public {
        rc = new RealityETH_v4_0(address(0)); // treasury 0x0: docked fees stay in the contract
        handler = new ClaimConservationHandler(rc);
        targetContract(address(handler));
    }

    // G-1: across ask/answer/fund/claim/withdraw the contract neither creates nor loses ETH.
    function invariant_value_conservation() public view {
        assertEq(address(rc).balance, handler.ghostIn() - handler.ghostOut(), "G-1: ETH conserved through claims");
    }

    function invariant_ledger_solvent() public view {
        assertLe(handler.ledgerBalance(), address(rc).balance, "ledger never exceeds contract balance");
    }

    // Sanity: a concrete ask -> two answers -> finalize+claim -> withdraw really runs and conserves,
    // so the invariants aren't passing vacuously (and the claim path is actually hit).
    function test_claim_lifecycle_conserves() public {
        handler.ask(0, uint96(3 ether));
        handler.answer(0, 0); // answer "1"
        handler.answer(0, 1); // answer "2" (wins, final)
        handler.finalizeAndClaim(0);
        handler.withdraw(1);
        assertEq(address(rc).balance, handler.ghostIn() - handler.ghostOut(), "conserved after a real claim");
        assertGt(handler.ghostOut(), 0, "a claim winner actually withdrew");
    }
}
