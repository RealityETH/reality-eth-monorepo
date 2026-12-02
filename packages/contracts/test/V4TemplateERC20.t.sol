// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_ERC20_v4_0} from "../src/RealityETH_ERC20-4.0.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";
import {IRealityETHErrors} from "../src/interfaces/IRealityETHErrors.sol";
import {IRealityETHErrors_ERC20} from "../src/interfaces/IRealityETHErrors_ERC20.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// New-ABI tests for the v4 structured template system on the ERC20 core: mirrors
/// V4Template.t.sol (which covers the ETH core) with token-amount ask/answer variants.
contract V4TemplateERC20Test is Test {
    RealityETH_ERC20_v4_0 internal rc;
    MockERC20 internal token;
    address internal arb = address(0xA4B);

    bytes32 internal constant INVALID = bytes32(type(uint256).max); // 0xff..ff
    bytes32 internal constant TOO_SOON = bytes32(type(uint256).max - 1); // 0xff..fe

    function setUp() public {
        token = new MockERC20();
        rc = new RealityETH_ERC20_v4_0(IERC20(address(token)), address(0));
        token.mint(address(this), 1_000_000 ether);
        token.approve(address(rc), type(uint256).max);
    }

    // ---- token initialization ----------------------------------------------

    // Constructor path: setUp deployed rc with the token, so it is wired and a second set reverts.
    function test_token_set_in_constructor() public view {
        assertEq(address(rc.token()), address(token), "token set via constructor");
    }

    function test_setToken_reverts_once_set() public {
        vm.expectRevert(IRealityETHErrors_ERC20.TokenCanOnlyBeInitializedOnce.selector);
        rc.setToken(IERC20(address(token)));
    }

    // Deferred path (used by clones): construct with the zero address, then set once via setToken.
    function test_token_set_via_setToken_when_deferred() public {
        RealityETH_ERC20_v4_0 rc2 = new RealityETH_ERC20_v4_0(IERC20(address(0)), address(0));
        assertEq(address(rc2.token()), address(0), "token deferred at construction");
        rc2.setToken(IERC20(address(token)));
        assertEq(address(rc2.token()), address(token), "token set via setToken");
    }

    function _one(string memory s) internal pure returns (string[] memory a) {
        a = new string[](1);
        a[0] = s;
    }

    function _none() internal pure returns (string[] memory) {
        return new string[](0);
    }

    function _rgb() internal pure returns (string[] memory a) {
        a = new string[](3);
        a[0] = "Red";
        a[1] = "Green";
        a[2] = "Blue";
    }

    // Ask with no bounty, no minBond and no asker-supplied metadata (the common case in these tests).
    function _ask(
        uint256 templateId,
        string[] memory params,
        string[] memory outcomes,
        address arbitrator,
        uint32 timeout,
        uint32 openingTs,
        uint256 nonce
    ) internal returns (bytes32) {
        return rc.askQuestionERC20(
            AskQuestionArgs(templateId, params, outcomes, "", "", "", arbitrator, timeout, openingTs, nonce, 0), 0
        );
    }

    function _boolTemplate(bool arbFromTpl, address arbitrator, bool minBondFromTpl, uint256 minBond)
        internal
        pure
        returns (Template memory)
    {
        return Template(
            AnswerType.Bool,
            0,
            false,
            false,
            false,
            false,
            arbFromTpl,
            minBondFromTpl,
            arbFromTpl ? arbitrator : address(0),
            minBondFromTpl ? minBond : 0,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
    }

    function _selectTemplate(string[] memory presetOutcomes) internal pure returns (Template memory) {
        return Template(
            AnswerType.SingleSelect,
            0,
            false,
            false,
            false,
            false,
            false,
            false,
            address(0),
            0,
            _one(""),
            presetOutcomes,
            "",
            "",
            ""
        );
    }

    function _assertionTemplate(bool tooSoon) internal pure returns (Template memory) {
        return Template(
            AnswerType.Assertion,
            0,
            tooSoon,
            false,
            false,
            false,
            false,
            false,
            address(0),
            0,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
    }

    function test_assertion_answer_validation() public {
        uint256 id = rc.createTemplate(_assertionTemplate(true));
        bytes32 qid = _ask(id, _one("Did it happen?"), _none(), arb, 30, 0, 0);
        // 0 ("no") is not a valid answer
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(0)), 0, 1);
        // only 1 ("true") is accepted
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1);
        assertEq(rc.questions(qid).bond, 1, "true recorded");
        // the universal sentinels are accepted (too-soon flag on)
        rc.submitAnswerERC20(qid, INVALID, 0, 2);
        rc.submitAnswerERC20(qid, TOO_SOON, 0, 4);
    }

    // ---- defaults + basic asking ------------------------------------------

    function test_default_templates() public view {
        assertEq(uint256(rc.getTemplate(0).answerType), uint256(AnswerType.Bool));
        assertEq(uint256(rc.getTemplate(1).answerType), uint256(AnswerType.Uint));
        assertEq(uint256(rc.getTemplate(2).answerType), uint256(AnswerType.SingleSelect));
        assertEq(uint256(rc.getTemplate(3).answerType), uint256(AnswerType.MultipleSelect));
        assertEq(uint256(rc.getTemplate(4).answerType), uint256(AnswerType.Datetime));
        assertEq(uint256(rc.getTemplate(5).answerType), uint256(AnswerType.Hash));
        assertEq(uint256(rc.getTemplate(6).answerType), uint256(AnswerType.Assertion));
    }

    function test_default_templates_expose_description() public {
        // Every default enables an asker-supplied description (no preset), no category, English lang.
        for (uint256 i = 0; i <= 6; i++) {
            Template memory t = rc.getTemplate(i);
            assertTrue(t.hasDescription, "default exposes a description");
            assertEq(bytes(t.description).length, 0, "description not preset (asker supplies it)");
            assertFalse(t.hasCategory, "no category");
            assertTrue(t.hasLang, "declares a language");
        }
        // Asking a default-template question with a description now works and is committed in the hash.
        string[] memory params = _one("Will it rain?");
        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(0, params, _none(), "some detail", "", "", arb, 30, 0, 0, 0), 0);
        bytes32 expected = keccak256(abi.encode(uint256(0), uint32(0), params, _none(), "some detail", "", ""));
        assertEq(rc.getContentHash(qid), expected, "asker description committed in the content hash");
        assertTrue(rc.getTemplate(0).hasAnsweredTooSoon, "defaults opt into the too-soon sentinel");
        assertTrue(rc.getTemplate(0).hasLang, "defaults declare a language");
        assertEq(rc.getTemplate(0).lang, "en", "defaults declare English");
    }

    // --- coverage: entrypoints / revert branches not otherwise exercised ---

    function test_arbitrator_ruling_must_pass_validation() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1);
        vm.prank(arb);
        rc.notifyOfArbitrationRequest(qid, address(this), type(uint256).max);
        vm.prank(arb);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerByArbitrator(qid, bytes32(uint256(2)), address(this));
    }

    function test_submitAnswer_respects_maxPrevious() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 10);
        vm.expectRevert(IRealityETHErrors.BondMustExceedMaxPrevious.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(0)), 5, 20);
    }

    function test_submitAnswer_reverts_past_finalization_deadline() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1);
        vm.warp(block.timestamp + 31);
        vm.expectRevert(IRealityETHErrors.FinalizationDeadlineMustNotHavePassed.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(0)), 0, 2);
    }

    function test_submitAnswerFor_credits_named_answerer_and_rejects_zero() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerForERC20(qid, bytes32(uint256(1)), 0, address(0xABCE), 5);
        assertEq(rc.getBond(qid), 5, "bond recorded for the named answerer");

        bytes32 qid2 = _ask(0, _one("Q2?"), _none(), arb, 30, 0, 1);
        vm.expectRevert(IRealityETHErrors.AnswererMustBeNonZero.selector);
        rc.submitAnswerForERC20(qid2, bytes32(uint256(1)), 0, address(0), 5);
    }

    function test_asker_category_rejected_when_unused() public {
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestionERC20(AskQuestionArgs(0, _one("Q?"), _none(), "", "a category", "", arb, 30, 0, 0, 0), 0);
    }

    function test_claim_reverts_on_bad_history_input() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1);
        vm.warp(block.timestamp + 31);
        bytes32[] memory hh = new bytes32[](1);
        hh[0] = bytes32(0);
        address[] memory ad = new address[](1);
        ad[0] = address(this);
        uint256[] memory bo = new uint256[](1);
        bo[0] = 999;
        bytes32[] memory an = new bytes32[](1);
        an[0] = bytes32(uint256(1));
        vm.expectRevert(IRealityETHErrors.HistoryInputProvidedDidNotMatchTheExpectedHash.selector);
        rc.claimWinnings(qid, hh, ad, bo, an);
    }

    function test_question_getters_return_state() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        uint256 t0 = block.timestamp;
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 3);
        assertEq(uint256(rc.getOpeningTS(qid)), 0, "openingTs");
        assertEq(uint256(rc.getTimeout(qid)), 30, "timeout");
        assertEq(uint256(rc.getFinalizeTS(qid)), t0 + 30, "finalizeTs");
        assertEq(rc.getBestAnswer(qid), bytes32(uint256(1)), "best answer");
        assertEq(rc.getBond(qid), 3, "bond");
        assertEq(rc.getMinBond(qid), 0, "minBond");
        assertTrue(rc.getContentHash(qid) != bytes32(0), "content hash set");
        assertTrue(rc.getHistoryHash(qid) != bytes32(0), "history hash set");
    }

    // a title with two interpolation slots: ["Will ", "", " beat ", "", "?"]
    function _twoSlotTemplate() internal pure returns (Template memory) {
        string[] memory parts = new string[](5);
        parts[0] = "Will ";
        parts[1] = "";
        parts[2] = " beat ";
        parts[3] = "";
        parts[4] = "?";
        return Template(
            AnswerType.Uint, 0, false, false, false, false, false, false, address(0), 0, parts, _none(), "", "", ""
        );
    }

    function test_params_must_match_title_slots() public {
        vm.expectRevert(IRealityETHErrors.ParamsLengthMismatch.selector);
        _ask(0, _none(), _none(), arb, 30, 0, 0); // 0 params for template 0's single slot

        string[] memory two = new string[](2);
        two[0] = "Alice";
        two[1] = "Bob";
        uint256 id = rc.createTemplate(_twoSlotTemplate());
        bytes32 qid = _ask(id, two, _none(), arb, 30, 0, 0); // two slots, two params
        assertTrue(qid != bytes32(0));
        vm.expectRevert(IRealityETHErrors.ParamsLengthMismatch.selector);
        _ask(id, _one("Alice"), _none(), arb, 30, 0, 0); // one param for two slots
    }

    function test_ask_stores_template_block_count() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        assertEq(uint256(rc.questions(qid).templateId), 0);
        assertEq(uint256(rc.questions(qid).createdBlock), block.number);
        assertEq(uint256(rc.questions(qid).outcomeCount), 0);
        assertEq(rc.getArbitrator(qid), arb);
    }

    // ---- answer validation -------------------------------------------------

    function test_bool_answer_validation() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(2)), 0, 2);
    }

    function test_invalid_and_too_soon_allowed_on_default() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerERC20(qid, INVALID, 0, 1);
        // default opts into hasAnsweredTooSoon, so the too-soon sentinel is accepted
        rc.submitAnswerERC20(qid, TOO_SOON, 0, 2);
        assertEq(rc.questions(qid).bond, 2, "too-soon sentinel recorded as the answer");
    }

    function test_too_soon_banned_when_template_opts_out() public {
        // a custom template with hasAnsweredTooSoon = false still bans the sentinel
        Template memory t = Template(
            AnswerType.Bool, 0, false, false, false, false, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
        uint256 id = rc.createTemplate(t);
        bytes32 qid = _ask(id, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerERC20(qid, TOO_SOON, 0, 1);
    }

    function test_single_select_ask_time_outcomes() public {
        uint256 id = rc.createTemplate(_selectTemplate(_none()));
        bytes32 qid = _ask(id, _one("Colour?"), _rgb(), arb, 30, 0, 0);
        assertEq(uint256(rc.questions(qid).outcomeCount), 3);
        rc.submitAnswerERC20(qid, bytes32(uint256(2)), 0, 1); // Blue
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(3)), 0, 2);
    }

    // ---- arbitrator / minBond from template --------------------------------

    function test_arbitrator_from_template_not_stored() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, false, 0));
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0);
        assertEq(rc.getArbitrator(qid), arb);
        assertEq(rc.questions(qid).arbitrator, address(0)); // left unwritten
    }

    function test_arbitrator_override_conflict_reverts() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, false, 0));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        _ask(id, _one("Q?"), _none(), address(0xBEEF), 30, 0, 0);
    }

    function test_minbond_from_template_enforced() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, true, 1000));
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0);
        assertEq(rc.getMinBond(qid), 1000);
        assertEq(rc.questions(qid).minBond, 0); // left unwritten
        vm.expectRevert(IRealityETHErrors.BondMustExceedTheMinimum.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 999);
        rc.submitAnswerERC20(qid, bytes32(uint256(1)), 0, 1000);
    }

    function test_template_can_fix_minbond_to_zero() public {
        uint256 id = rc.createTemplate(_boolTemplate(false, arb, true, 0));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestionERC20(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", arb, 30, 0, 0, 5), 0);
        bytes32 qid = _ask(id, _one("Q?"), _none(), arb, 30, 0, 0);
        assertEq(rc.getMinBond(qid), 0);
    }

    function test_create_rejects_arbitrator_set_without_from_template_flag() public {
        Template memory t = Template(
            AnswerType.Bool,
            0,
            false,
            false,
            false,
            false,
            false,
            false,
            address(0xA4B),
            0,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
        vm.expectRevert(IRealityETHErrors.TemplateFieldInvalid.selector);
        rc.createTemplate(t);
    }

    function test_create_rejects_minbond_set_without_from_template_flag() public {
        Template memory t = Template(
            AnswerType.Bool,
            0,
            false,
            false,
            false,
            false,
            false,
            false,
            address(0),
            1000,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
        vm.expectRevert(IRealityETHErrors.TemplateFieldInvalid.selector);
        rc.createTemplate(t);
    }

    // ---- template validation -----------------------------------------------

    function test_template_validation_rejects_bad() public {
        vm.expectRevert(IRealityETHErrors.TemplateDecimalsInvalid.selector);
        rc.createTemplate(
            Template(
                AnswerType.Bool,
                5,
                false,
                false,
                false,
                false,
                false,
                false,
                address(0),
                0,
                _one(""),
                _none(),
                "",
                "",
                ""
            )
        );
        vm.expectRevert(IRealityETHErrors.TemplateOutcomesInvalid.selector);
        rc.createTemplate(
            Template(
                AnswerType.Bool,
                0,
                false,
                false,
                false,
                false,
                false,
                false,
                address(0),
                0,
                _one(""),
                _rgb(),
                "",
                "",
                ""
            )
        );
        // decimals above the max (63) on a Uint type
        vm.expectRevert(IRealityETHErrors.TemplateDecimalsInvalid.selector);
        rc.createTemplate(
            Template(
                AnswerType.Uint,
                64,
                false,
                false,
                false,
                false,
                false,
                false,
                address(0),
                0,
                _one(""),
                _none(),
                "",
                "",
                ""
            )
        );
    }

    // --- isProposedAnswerValid: read-only mirror of the answer-submission validity check ---

    function test_isProposedAnswerValid_mirrors_validation() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        assertTrue(rc.isProposedAnswerValid(qid, bytes32(uint256(1))), "1 valid for bool");
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(2))), "2 invalid for bool");
        assertTrue(rc.isProposedAnswerValid(qid, INVALID), "INVALID always valid");

        // A submission the getter rejects reverts with the same validity error.
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerERC20(qid, bytes32(uint256(2)), 0, 1);
    }

    // --- getters revert for a nonexistent question rather than returning defaults / template-0 data ---

    function test_question_getters_revert_for_nonexistent() public {
        bytes32 ghost = keccak256("does-not-exist");
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.getBond(ghost);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.getArbitrator(ghost);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.isPendingArbitration(ghost);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.getTemplateForQuestion(ghost);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.getBondTiers(ghost);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.getAnswerFeeForBond(ghost, 1);
        vm.expectRevert(IRealityETHErrors.QuestionMustExist.selector);
        rc.isProposedAnswerValid(ghost, bytes32(0));

        // isFinalized stays a non-reverting predicate: a question that doesn't exist is simply not finalized.
        assertFalse(rc.isFinalized(ghost), "nonexistent question is not finalized");
    }

    // --- MultipleSelect outcomes are capped below the reserved sentinels ---

    function _outcomes(uint256 count) internal pure returns (string[] memory a) {
        a = new string[](count);
        for (uint256 i = 0; i < count; i++) {
            a[i] = "o";
        }
    }

    function test_multiselect_outcomes_capped_at_250() public {
        Template memory t = Template(
            AnswerType.MultipleSelect,
            0,
            false,
            false,
            false,
            false,
            false,
            false,
            address(0),
            0,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
        uint256 id = rc.createTemplate(t);

        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Pick?"), _outcomes(251), arb, 30, 0, 0);

        bytes32 qid = _ask(id, _one("Pick?"), _outcomes(250), arb, 30, 0, 0);

        bytes32 allSelected = bytes32((uint256(1) << 250) - 1);
        assertTrue(rc.isProposedAnswerValid(qid, allSelected), "all-selected mask is valid");
        assertTrue(allSelected != INVALID && allSelected != TOO_SOON, "mask is distinct from the sentinels");
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(1) << 250)), "bit 250 is out of range");

        rc.submitAnswerERC20(qid, allSelected, 0, 1);
        assertEq(rc.questions(qid).bestAnswer, allSelected, "all-selected recorded as the answer, not INVALID");
    }

    function test_singleselect_outcomes_capped_at_250() public {
        // SingleSelect shares the 250 cap for consistency (its index answers never approach the sentinels).
        uint256 id = rc.createTemplate(_selectTemplate(_none()));
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Pick?"), _outcomes(251), arb, 30, 0, 0);
        bytes32 qid = _ask(id, _one("Pick?"), _outcomes(250), arb, 30, 0, 0);
        assertTrue(rc.isProposedAnswerValid(qid, bytes32(uint256(249))), "index 249 valid");
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(250))), "index 250 out of range");
    }

    // --- reopenQuestionERC20 across the template-defined / question-defined field combinations ---

    function _reopenableTemplate(bool arbFromTpl, address tArb, bool minBondFromTpl, uint256 tMin)
        internal
        pure
        returns (Template memory)
    {
        return Template(
            AnswerType.Bool,
            0,
            true, // hasAnsweredTooSoon -> reopenable
            false,
            false,
            false,
            arbFromTpl,
            minBondFromTpl,
            arbFromTpl ? tArb : address(0),
            minBondFromTpl ? tMin : 0,
            _one(""),
            _none(),
            "",
            "",
            ""
        );
    }

    function _settleTooSoon(bytes32 qid, uint256 bond) internal {
        rc.submitAnswerERC20(qid, TOO_SOON, 0, bond);
        vm.warp(block.timestamp + 31);
        assertTrue(rc.isSettledTooSoon(qid), "precondition: settled too soon");
    }

    function _checkReopenCombo(bool arbFromTpl, bool minBondFromTpl) internal {
        address tArb = address(0xABCD);
        address qArb = address(0xBEEF);
        uint256 tMin = 50;
        uint256 qMin = 20;

        uint256 id = rc.createTemplate(_reopenableTemplate(arbFromTpl, tArb, minBondFromTpl, tMin));

        address argArb = arbFromTpl ? address(0) : qArb;
        uint256 argMin = minBondFromTpl ? 0 : qMin;
        address effArb = arbFromTpl ? tArb : qArb;
        uint256 effMin = minBondFromTpl ? tMin : qMin;

        bytes32 qid =
            rc.askQuestionERC20(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", argArb, 30, 0, 0, argMin), 0);
        assertEq(rc.getArbitrator(qid), effArb, "ask: effective arbitrator");
        assertEq(rc.getMinBond(qid), effMin, "ask: effective minBond");

        _settleTooSoon(qid, effMin == 0 ? 1 : effMin);

        bytes32 rqid = rc.reopenQuestionERC20(
            AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", argArb, 30, 0, 1, argMin), qid, 0
        );
        assertTrue(rqid != qid && rqid != bytes32(0), "reopened to a fresh question");
        assertEq(rc.getArbitrator(rqid), effArb, "reopen: effective arbitrator preserved");
        assertEq(rc.getMinBond(rqid), effMin, "reopen: effective minBond preserved");
    }

    function test_reopen_handles_all_template_question_combos() public {
        _checkReopenCombo(false, false);
        _checkReopenCombo(true, false);
        _checkReopenCombo(false, true);
        _checkReopenCombo(true, true);
    }

    // --- Asker-supplied description/category/lang (template tri-state: enabled but not preset) ---

    event LogNewQuestionMetadata(bytes32 indexed questionId, string description, string category, string lang);

    function _askerMetaTemplate() internal pure returns (Template memory) {
        return Template(
            AnswerType.Bool, 0, false, true, true, true, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
    }

    function test_asker_metadata_committed_and_emitted() public {
        uint256 id = rc.createTemplate(_askerMetaTemplate());
        string[] memory params = _one("Will it rain?");
        vm.expectEmit(false, false, false, true);
        emit LogNewQuestionMetadata(bytes32(0), "A fuller description", "weather", "fr");
        bytes32 qid = rc.askQuestionERC20(
            AskQuestionArgs(id, params, _none(), "A fuller description", "weather", "fr", arb, 30, 0, 0, 0), 0
        );
        bytes32 expected =
            keccak256(abi.encode(id, uint32(0), params, _none(), "A fuller description", "weather", "fr"));
        assertEq(rc.getContentHash(qid), expected, "asker metadata is committed in the content hash");
    }

    function test_asker_metadata_rejected_when_preset() public {
        Template memory t = _askerMetaTemplate();
        t.description = "fixed by the template";
        uint256 id = rc.createTemplate(t);
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestionERC20(
            AskQuestionArgs(id, _one("Q?"), _none(), "asker tries to override", "", "", arb, 30, 0, 0, 0), 0
        );
    }
}
