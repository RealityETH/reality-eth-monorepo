// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_ERC20_v4_0} from "../src/RealityETH_ERC20-4.0.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {AnswerType, Template, BondTier, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// Stateful invariant test for value conservation on the ERC20 core
/// (see V4_SPEC_AND_INVARIANTS.md §9 G-1, §8 E-3). A handler drives random
/// askERC20 / answerERC20 / fundERC20 / withdraw sequences across several actors, exercising the
/// `_deductTokensOrRevert` pull path.
///
/// Conservation is expressed as: the contract neither mints nor burns tokens, so the total token
/// supply held across {contract, actors, arbitrator} is constant. (A 0x0 treasury "burn" just leaves
/// the tokens credited internally inside the contract, so they still count.) Claim/finalize is not
/// exercised here (time does not advance); the bond-claim-fee path is covered by BondClaim tests.
contract ConservationERC20Handler is Test {
    RealityETH_ERC20_v4_0 public rc;
    MockERC20 public token;
    address internal constant ARB = address(0xA4B);
    uint256 internal constant MIN_BOND = 1000;
    uint256 internal constant CAP = 1e24;
    uint256 internal constant PER_ACTOR = 1e30;

    uint256 public plainTid;
    uint256 public tieredTid;
    bytes32[] public qids;
    address[4] public actors;
    uint256 public nonce;

    constructor(RealityETH_ERC20_v4_0 _rc, MockERC20 _token) {
        rc = _rc;
        token = _token;
        for (uint256 i = 0; i < 4; i++) {
            actors[i] = address(uint160(0xB000 + i));
            token.mint(actors[i], PER_ACTOR);
            vm.prank(actors[i]);
            token.approve(address(rc), type(uint256).max);
        }
        plainTid = rc.createTemplate(_uintTemplate());
        tieredTid = rc.createTemplate(_uintTemplate(), _tiers());
    }

    function ask(uint256 actorSeed, uint96 bounty, bool tiered) external {
        address a = actors[actorSeed % 4];
        uint256 b = bound(uint256(bounty), 0, CAP);
        uint256 tid = tiered ? tieredTid : plainTid;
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
        address a = actors[actorSeed % 4];
        uint256 cur = rc.questions(qid).bond;
        uint256 targetBond = cur == 0 ? MIN_BOND : cur * 2;
        if (targetBond > CAP) return;
        uint256 value = targetBond * 2; // headroom for any tier fee (see ETH conservation test)
        vm.prank(a);
        try rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, value) {} catch {}
    }

    function fund(uint256 qSeed, uint256 actorSeed, uint96 amt) external {
        if (qids.length == 0) return;
        bytes32 qid = qids[qSeed % qids.length];
        address a = actors[actorSeed % 4];
        uint256 v = bound(uint256(amt), 0, CAP);
        vm.prank(a);
        try rc.fundAnswerBountyERC20(qid, v) {} catch {}
    }

    function withdraw(uint256 actorSeed) external {
        address a = actors[actorSeed % 4];
        vm.prank(a);
        try rc.withdraw() {} catch {}
    }

    function withdrawArb() external {
        vm.prank(ARB);
        try rc.withdraw() {} catch {}
    }

    // Total tokens across the closed set {contract, actors, arbitrator}.
    function heldTokens() external view returns (uint256 s) {
        s = token.balanceOf(address(rc));
        for (uint256 i = 0; i < 4; i++) {
            s += token.balanceOf(actors[i]);
        }
        s += token.balanceOf(ARB);
    }

    // Internal credited (withdrawable) balances.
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

contract V4ConservationERC20Test is Test {
    RealityETH_ERC20_v4_0 internal rc;
    MockERC20 internal token;
    ConservationERC20Handler internal handler;
    uint256 internal total;

    function setUp() public {
        token = new MockERC20();
        rc = new RealityETH_ERC20_v4_0(IERC20(address(token)), address(0)); // treasury 0x0
        handler = new ConservationERC20Handler(rc, token);
        total = handler.heldTokens(); // fixed supply held by the closed set after minting
        targetContract(address(handler));
    }

    // G-1 (ERC20 form): the contract mints/burns no tokens, so the total across {contract, actors,
    // arbitrator} never changes.
    function invariant_token_conservation() public view {
        assertEq(handler.heldTokens(), total, "no tokens created or destroyed");
    }

    // The withdrawable ledger never promises more tokens than the contract actually holds.
    function invariant_ledger_solvent() public view {
        assertLe(handler.ledgerBalance(), token.balanceOf(address(rc)), "ledger <= tokens held by contract");
    }

    // Sanity: the handler really pulls tokens into the contract (invariants above aren't vacuous).
    function test_handler_moves_tokens() public {
        uint256 rcBefore = token.balanceOf(address(rc));
        handler.ask(0, uint96(10 ether), true);
        handler.answer(0, 0);
        assertGt(token.balanceOf(address(rc)), rcBefore, "tokens pulled into the contract");
        assertEq(handler.heldTokens(), total, "conserved after real ops");
    }
}
