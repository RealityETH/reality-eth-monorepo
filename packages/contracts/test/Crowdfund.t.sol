// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {RealityETHStd} from "./StdSetup.t.sol";
import {RealityETH_Crowdfund, CrowdfundHolder, IRealityETHAnswerable} from "../src/RealityETH_Crowdfund.sol";

contract EthRejector {
    function join(RealityETH_Crowdfund crowdfund, bytes32 id) external payable {
        crowdfund.deposit{value: msg.value}(id, 0);
    }
}

/// RealityETH_Crowdfund against the contract under test (REALITYETH env var), ETH or ERC20, using the standard
/// fixture's question (bounty 1000, timeout 30). An outside answer of 1 at bond 100 stands; the crowdfund answers 2
/// at bond 200 over a current bond of at most 100.
contract CrowdfundTest is RealityETHStd {
    RealityETH_Crowdfund internal crowdfund;
    bytes32 internal id;

    address internal answerer = makeAddr("answerer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal rival = makeAddr("rival");

    uint256 internal constant ANSWER = 2;
    uint256 internal constant OTHER = 1;
    uint256 internal constant BOND = 200;

    function setUp() public override {
        super.setUp();
        crowdfund = new RealityETH_Crowdfund();
        _submit(question_id, OTHER, 0, 100, answerer);
        id = crowdfund.createCrowdfund(IRealityETHAnswerable(address(rc)), question_id, _answer(ANSWER), BOND, 100);
    }

    function test_createReadsTheToken() public view {
        RealityETH_Crowdfund.Crowdfund memory c = crowdfund.getCrowdfund(id);
        assertEq(c.token, isERC20 ? address(token) : address(0));
        assertEq(c.bond, BOND);
        assertEq(id, crowdfund.crowdfundId(IRealityETHAnswerable(address(rc)), question_id, _answer(ANSWER), BOND, 100));
    }

    function test_createRejectsDuplicatesAndBadInput() public {
        vm.expectRevert(RealityETH_Crowdfund.CrowdfundExists.selector);
        crowdfund.createCrowdfund(IRealityETHAnswerable(address(rc)), question_id, _answer(ANSWER), BOND, 100);
        vm.expectRevert(RealityETH_Crowdfund.BondIsZero.selector);
        crowdfund.createCrowdfund(IRealityETHAnswerable(address(rc)), question_id, _answer(ANSWER), 0, 100);
        vm.expectRevert(RealityETH_Crowdfund.NoRealityETH.selector);
        crowdfund.createCrowdfund(IRealityETHAnswerable(rival), question_id, _answer(ANSWER), BOND, 100);
    }

    function test_fillingDepositPostsAndLocksDeposits() public {
        _contribute(alice, 150);
        assertFalse(crowdfund.getCrowdfund(id).posted);
        _fill(bob, 100);
        assertEq(crowdfund.deposits(id, bob), 50);
        assertEq(_bal(bob), 50);
        assertTrue(crowdfund.getCrowdfund(id).posted);
        assertEq(rc.getBestAnswer(question_id), _answer(ANSWER));
        assertEq(_bal(address(crowdfund)), 0);

        vm.prank(alice);
        vm.expectRevert(RealityETH_Crowdfund.AlreadyPosted.selector);
        crowdfund.withdraw(id);
        _fund(rival, 1);
        vm.expectRevert(RealityETH_Crowdfund.AlreadyPosted.selector);
        _depositAs(rival, 1);
    }

    function test_winSharesThePayoutProRata() public {
        _contribute(alice, 150);
        _fill(bob, 50);

        _advanceClock(TIMEOUT + 1);
        _claimAll();
        uint256 total = BOND + _subFee(100) + 1000;
        assertEq(crowdfund.claimable(id, alice), total * 150 / BOND);

        _claimFor(alice, total * 150 / BOND);
        _claimFor(bob, total * 50 / BOND);
        assertLe(_bal(address(crowdfund)), 1);
        _claimFor(alice, 0);
    }

    function test_laterSameAnswerPaysTheTakeoverInTwoClaims() public {
        _contribute(alice, 150);
        _fill(bob, 50);
        _submit(question_id, ANSWER, 0, 400, rival);
        _advanceClock(TIMEOUT + 1);

        _claim(0, 2);
        _claimFor(alice, 150);
        _claim(2, 3);
        uint256 total = BOND + _subFee(BOND) + _subFee(100);
        _claimFor(alice, total * 150 / BOND - 150);
        _claimFor(bob, total * 50 / BOND);
    }

    function test_lostAnswerPaysNothing() public {
        _contribute(alice, 150);
        _fill(bob, 50);
        _submit(question_id, OTHER, 0, 400, rival);
        _advanceClock(TIMEOUT + 1);
        _claimAll();
        _claimFor(alice, 0);
        _claimFor(bob, 0);
    }

    function test_fillingDepositRevertsWhileTheAnswerStandsThenRefunds() public {
        _contribute(alice, 150);
        _submit(question_id, ANSWER, 0, 200, rival);
        _fund(bob, 50);
        vm.expectRevert(RealityETH_Crowdfund.AnswerAlreadyStands.selector);
        _depositAs(bob, 50);
        _depositAs(bob, 49);
        assertFalse(crowdfund.getCrowdfund(id).posted);
        vm.prank(bob);
        crowdfund.withdraw(id);
        vm.prank(alice);
        crowdfund.withdraw(id);
        assertEq(_bal(alice), 150);
        assertEq(_bal(bob), 50);
        assertEq(_bal(address(crowdfund)), 0);
    }

    function test_fillingDepositRevertsWhenRealityETHRefuses() public {
        _contribute(alice, 150);
        _submit(question_id, OTHER + 2, 0, 200, rival);
        _fund(bob, 50);
        vm.expectRevert();
        _depositAs(bob, 50);
        assertEq(crowdfund.getCrowdfund(id).totalDeposited, 150);
        vm.expectRevert(RealityETH_Crowdfund.NothingToDeposit.selector);
        _depositAs(bob, 0);
    }

    function test_fillsOnceTheStandingAnswerIsOverturned() public {
        id = crowdfund.createCrowdfund(IRealityETHAnswerable(address(rc)), question_id, _answer(ANSWER), 800, 400);
        _submit(question_id, ANSWER, 0, 200, rival);
        _contribute(alice, 600);
        _fund(bob, 200);
        vm.expectRevert(RealityETH_Crowdfund.AnswerAlreadyStands.selector);
        _depositAs(bob, 200);

        _submit(question_id, OTHER, 0, 400, answerer);
        _depositAs(bob, 200);
        assertTrue(crowdfund.getCrowdfund(id).posted);
        assertEq(rc.getBestAnswer(question_id), _answer(ANSWER));
        assertEq(_bal(address(crowdfund)), 0);
    }

    function test_holderOnlyServesTheCrowdfund() public {
        _contribute(alice, 150);
        _fill(bob, 50);
        address holder = crowdfund.holderOf(id);
        address tokenAddr = crowdfund.getCrowdfund(id).token;
        assertGt(holder.code.length, 0);
        vm.expectRevert(CrowdfundHolder.OnlyCrowdfund.selector);
        CrowdfundHolder(payable(holder)).collect(IRealityETHAnswerable(address(rc)), tokenAddr);
    }

    function test_ethContributorThatRejectsPaymentOnlyBlocksItself() public {
        if (isERC20) vm.skip(true);
        EthRejector rejector = new EthRejector();
        rejector.join{value: 50}(crowdfund, id);
        _fill(alice, 150);
        _advanceClock(TIMEOUT + 1);
        _claimAll();
        vm.expectRevert(RealityETH_Crowdfund.TransferFailed.selector);
        crowdfund.claim(id, address(rejector));
        uint256 total = BOND + _subFee(100) + 1000;
        _claimFor(alice, total * 150 / BOND);
    }

    function _fund(address who, uint256 amount) internal {
        if (isERC20) {
            token.mint(who, amount);
            vm.prank(who);
            token.approve(address(crowdfund), type(uint256).max);
        } else {
            vm.deal(who, who.balance + amount);
        }
    }

    function _depositAs(address who, uint256 amount) internal {
        vm.prank(who);
        if (isERC20) crowdfund.deposit(id, amount);
        else crowdfund.deposit{value: amount}(id, 0);
    }

    function _contribute(address who, uint256 amount) internal {
        _fund(who, amount);
        _depositAs(who, amount);
    }

    function _bal(address who) internal view returns (uint256) {
        return isERC20 ? token.balanceOf(who) : who.balance;
    }

    /// The deposit that fills the crowdfund, which posts its answer; records the post for claimWinnings.
    function _fill(address who, uint256 amount) internal {
        bytes32 beforeHash = _histHash(question_id);
        _contribute(who, amount);
        assertTrue(crowdfund.getCrowdfund(id).posted);
        hHash.push(beforeHash);
        hBond.push(BOND);
        hAnswer.push(_answer(ANSWER));
        hAddr.push(crowdfund.holderOf(id));
        hNonce.push(0);
    }

    function _claimAll() internal {
        _claim(0, hHash.length);
    }

    function _claim(uint256 from, uint256 to) internal {
        (bytes32[] memory hashes, address[] memory addrs, uint256[] memory bonds, bytes32[] memory answers) =
            _claimSlice(from, to);
        rc.claimWinnings(question_id, hashes, addrs, bonds, answers);
    }

    function _claimFor(address who, uint256 expected) internal {
        uint256 before = _bal(who);
        vm.prank(rival);
        crowdfund.claim(id, who);
        assertEq(_bal(who) - before, expected);
    }
}
