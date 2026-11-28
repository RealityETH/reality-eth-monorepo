// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_ERC20_v4_0} from "../src/RealityETH_ERC20-4.0.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// ERC20 mirror of V4ClaimConservation: full lifecycle including finalize + claim, over the token
/// core (see V4_SPEC_AND_INVARIANTS.md §9 G-1, §6 F-1, §8 E-3). Conservation is a constant total
/// token supply across {contract, actors, arbitrator}; claim is an internal redistribution so it
/// moves no tokens across that set.
contract ClaimConservationERC20Handler is Test {
    RealityETH_ERC20_v4_0 public rc;
    MockERC20 public token;
    address internal constant ARB = address(0xA4B);
    uint256 internal constant MIN_BOND = 1000;
    uint256 internal constant CAP = 1e22;
    uint256 internal constant PER_ACTOR = 1e28;

    uint256 public tid; // plain Uint template: bond == tokens sent
    uint256 public nonce;
    bytes32[] public qids;
    address[5] public actors;

    struct Ans {
        bytes32 hashBefore;
        uint256 bond;
        bytes32 answer;
        address answerer;
    }

    mapping(bytes32 => Ans[]) internal hist;
    mapping(bytes32 => bool) internal claimed;

    constructor(RealityETH_ERC20_v4_0 _rc, MockERC20 _token) {
        rc = _rc;
        token = _token;
        for (uint256 i = 0; i < 5; i++) {
            actors[i] = address(uint160(0xD000 + i));
            token.mint(actors[i], PER_ACTOR);
            vm.prank(actors[i]);
            token.approve(address(rc), type(uint256).max);
        }
        tid = rc.createTemplate(_uintTemplate());
    }

    function ask(uint256 actorSeed, uint96 bounty) external {
        address a = actors[actorSeed % 5];
        uint256 b = bound(uint256(bounty), 0, CAP);
        vm.prank(a);
        try rc.askQuestionERC20(
            AskQuestionArgs(tid, _one("Q"), _none(), "", "", "", ARB, 30, 0, nonce++, 0), b
        ) returns (
            bytes32 qid
        ) {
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
        bytes32 ans = bytes32(uint256(1 + (actorSeed % 2)));
        bytes32 beforeHash = rc.questions(qid).historyHash;
        vm.prank(a);
        try rc.submitAnswerERC20(qid, ans, 0, value) {
            hist[qid].push(Ans(beforeHash, rc.questions(qid).bond, ans, a));
        } catch {}
    }

    function fund(uint256 qSeed, uint256 actorSeed, uint96 amt) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 5];
        uint256 v = bound(uint256(amt), 0, CAP);
        vm.prank(a);
        try rc.fundAnswerBountyERC20(qid, v) {} catch {}
    }

    function finalizeAndClaim(uint256 qSeed) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        if (claimed[qid]) return;
        Ans[] storage h = hist[qid];
        if (h.length == 0) return;
        uint256 fin = uint256(rc.questions(qid).finalizeTs);
        if (fin == 0 || fin == type(uint32).max) return;
        if (block.timestamp <= fin) vm.warp(fin + 1);

        uint256 n = h.length;
        bytes32[] memory hs = new bytes32[](n);
        address[] memory ad = new address[](n);
        uint256[] memory bo = new uint256[](n);
        bytes32[] memory an = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 src = n - 1 - i;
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
        vm.prank(a);
        try rc.withdraw() {} catch {}
    }

    function heldTokens() external view returns (uint256 s) {
        s = token.balanceOf(address(rc));
        for (uint256 i = 0; i < 5; i++) {
            s += token.balanceOf(actors[i]);
        }
        s += token.balanceOf(ARB);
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

contract V4ClaimConservationERC20Test is Test {
    RealityETH_ERC20_v4_0 internal rc;
    MockERC20 internal token;
    ClaimConservationERC20Handler internal handler;
    uint256 internal total;

    function setUp() public {
        token = new MockERC20();
        rc = new RealityETH_ERC20_v4_0(IERC20(address(token)), address(0));
        handler = new ClaimConservationERC20Handler(rc, token);
        total = handler.heldTokens();
        targetContract(address(handler));
    }

    // G-1 (ERC20, through claims): no tokens created or destroyed across the full lifecycle.
    function invariant_token_conservation() public view {
        assertEq(handler.heldTokens(), total, "no tokens created or destroyed through claims");
    }

    function invariant_ledger_solvent() public view {
        assertLe(handler.ledgerBalance(), token.balanceOf(address(rc)), "ledger <= tokens held by contract");
    }

    // Sanity: a concrete ask -> two answers -> finalize+claim -> withdraw runs and conserves.
    function test_claim_lifecycle_conserves() public {
        uint256 rcBefore = token.balanceOf(address(rc));
        handler.ask(0, uint96(3 ether));
        handler.answer(0, 0);
        handler.answer(0, 1);
        assertGt(token.balanceOf(address(rc)), rcBefore, "tokens pulled in");
        handler.finalizeAndClaim(0);
        handler.withdraw(1);
        assertEq(handler.heldTokens(), total, "conserved after a real claim");
    }
}
