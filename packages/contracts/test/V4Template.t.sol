// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RealityETH_v4_0} from "../src/RealityETH-4.0.sol";
import {IRealityETHErrors} from "../src/interfaces/IRealityETHErrors.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";
import {Vm} from "forge-std/Vm.sol";

/// New-ABI tests for the v4 structured template system: createTemplate(Template),
/// string[] params, ask-time string[] outcomes, and on-chain answer validation.
/// Deploys the source directly; the version-matrix harness (RealityETHBase)
/// predates this ABI and does not cover it.
contract V4TemplateTest is Test {
    RealityETH_v4_0 internal rc;
    address internal arb = address(0xA4B);

    bytes32 internal constant INVALID = bytes32(type(uint256).max); // 0xff..ff
    bytes32 internal constant TOO_SOON = bytes32(type(uint256).max - 1); // 0xff..fe

    function setUp() public {
        rc = new RealityETH_v4_0(address(0));
        vm.deal(address(this), 100 ether);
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

    // Ask with no minBond and no asker-supplied metadata (the common case in these tests).
    function _ask(
        uint256 templateId,
        string[] memory params,
        string[] memory outcomes,
        address arbitrator,
        uint32 timeout,
        uint32 openingTs,
        uint256 nonce
    ) internal returns (bytes32) {
        return rc.askQuestion(
            AskQuestionArgs(templateId, params, outcomes, "", "", "", arbitrator, timeout, openingTs, nonce, 0)
        );
    }

    function _outcomes(uint256 count) internal pure returns (string[] memory a) {
        a = new string[](count);
        for (uint256 i = 0; i < count; i++) {
            a[i] = "o";
        }
    }

    function _selectTemplate(AnswerType at, string[] memory presetOutcomes) internal pure returns (Template memory) {
        return
            Template(
                at, 0, false, false, false, false, false, false, address(0), 0, _one(""), presetOutcomes, "", "", ""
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

    // ---- default templates --------------------------------------------------

    function test_default_templates() public view {
        assertEq(uint256(rc.getTemplate(0).answerType), uint256(AnswerType.Bool));
        assertEq(uint256(rc.getTemplate(1).answerType), uint256(AnswerType.Uint));
        assertEq(uint256(rc.getTemplate(1).decimals), 18);
        assertEq(uint256(rc.getTemplate(2).answerType), uint256(AnswerType.SingleSelect));
        assertEq(uint256(rc.getTemplate(3).answerType), uint256(AnswerType.MultipleSelect));
        assertEq(uint256(rc.getTemplate(4).answerType), uint256(AnswerType.Datetime));
        assertEq(uint256(rc.getTemplate(5).answerType), uint256(AnswerType.Hash));
        assertEq(uint256(rc.getTemplate(6).answerType), uint256(AnswerType.Assertion));
        assertTrue(rc.getTemplate(0).hasAnsweredTooSoon, "defaults opt into the too-soon sentinel");
        assertTrue(rc.getTemplate(0).hasLang, "defaults declare a language");
        assertEq(rc.getTemplate(0).lang, "en", "defaults declare English");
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
        bytes32 qid = rc.askQuestion(AskQuestionArgs(0, params, _none(), "some detail", "", "", arb, 30, 0, 0, 0));
        bytes32 expected = keccak256(abi.encode(uint256(0), uint32(0), params, _none(), "some detail", "", ""));
        assertEq(rc.getContentHash(qid), expected, "asker description committed in the content hash");
    }

    // --- coverage: entrypoints / revert branches not otherwise exercised ---

    // V-1 for the arbitrator path: a ruling outside the template's options reverts, like a user answer.
    function test_arbitrator_ruling_must_pass_validation() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0); // default Bool template
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0);
        vm.prank(arb);
        rc.notifyOfArbitrationRequest(qid, address(this), type(uint256).max);
        vm.prank(arb);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswerByArbitrator(qid, bytes32(uint256(2)), address(this)); // 2 is not a valid bool answer
    }

    // maxPrevious front-run guard: a maxPrevious below the current bond reverts.
    function test_submitAnswer_respects_maxPrevious() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 10}(qid, bytes32(uint256(1)), 0); // current bond 10
        vm.expectRevert(IRealityETHErrors.BondMustExceedMaxPrevious.selector);
        rc.submitAnswer{value: 20}(qid, bytes32(uint256(0)), 5); // maxPrevious 5 < 10
    }

    // A question whose finalization deadline has passed is no longer open.
    function test_submitAnswer_reverts_past_finalization_deadline() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0); // finalizeTs = now + 30
        vm.warp(block.timestamp + 31);
        vm.expectRevert(IRealityETHErrors.FinalizationDeadlineMustNotHavePassed.selector);
        rc.submitAnswer{value: 2}(qid, bytes32(uint256(0)), 0);
    }

    // submitAnswerFor credits a named answerer; a zero answerer is rejected.
    function test_submitAnswerFor_credits_named_answerer_and_rejects_zero() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswerFor{value: 5}(qid, bytes32(uint256(1)), 0, address(0xABCE));
        assertEq(rc.getBond(qid), 5, "bond recorded for the named answerer");

        bytes32 qid2 = _ask(0, _one("Q2?"), _none(), arb, 30, 0, 1); // fresh question
        vm.expectRevert(IRealityETHErrors.AnswererMustBeNonZero.selector);
        rc.submitAnswerFor{value: 5}(qid2, bytes32(uint256(1)), 0, address(0));
    }

    // The category override branch: default template 0 enables description + lang but not category.
    function test_asker_category_rejected_when_unused() public {
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestion(AskQuestionArgs(0, _one("Q?"), _none(), "", "a category", "", arb, 30, 0, 0, 0));
    }

    // A claim whose supplied history doesn't hash to the stored chain reverts.
    function test_claim_reverts_on_bad_history_input() public {
        bytes32 qid = _ask(0, _one("Q?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0);
        vm.warp(block.timestamp + 31); // finalize
        bytes32[] memory hh = new bytes32[](1);
        hh[0] = bytes32(0);
        address[] memory ad = new address[](1);
        ad[0] = address(this);
        uint256[] memory bo = new uint256[](1);
        bo[0] = 999; // wrong bond -> hash mismatch
        bytes32[] memory an = new bytes32[](1);
        an[0] = bytes32(uint256(1));
        vm.expectRevert(IRealityETHErrors.HistoryInputProvidedDidNotMatchTheExpectedHash.selector);
        rc.claimWinnings(qid, hh, ad, bo, an);
    }

    // Read-only getters return a live question's stored state.
    function test_question_getters_return_state() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        uint256 t0 = block.timestamp;
        rc.submitAnswer{value: 3}(qid, bytes32(uint256(1)), 0);
        assertEq(uint256(rc.getOpeningTS(qid)), 0, "openingTs");
        assertEq(uint256(rc.getTimeout(qid)), 30, "timeout");
        assertEq(uint256(rc.getFinalizeTS(qid)), t0 + 30, "finalizeTs");
        assertEq(rc.getBestAnswer(qid), bytes32(uint256(1)), "best answer");
        assertEq(rc.getBond(qid), 3, "bond");
        assertEq(rc.getMinBond(qid), 0, "minBond");
        assertTrue(rc.getContentHash(qid) != bytes32(0), "content hash set");
        assertTrue(rc.getHistoryHash(qid) != bytes32(0), "history hash set");
    }

    function test_getTemplate_out_of_range_reverts() public {
        vm.expectRevert(IRealityETHErrors.TemplateMustExist.selector);
        rc.getTemplate(7);
    }

    // ---- asking -------------------------------------------------------------

    function test_ask_stores_template_and_block() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        assertEq(uint256(rc.questions(qid).templateId), 0);
        assertEq(uint256(rc.questions(qid).createdBlock), block.number);
        assertEq(uint256(rc.questions(qid).outcomeCount), 0);
    }

    function test_ask_unknown_template_reverts() public {
        vm.expectRevert(IRealityETHErrors.TemplateMustExist.selector);
        _ask(99, _one("Nope"), _none(), arb, 30, 0, 0);
    }

    // a title with two interpolation slots: ["Will ", "", " beat ", "", "?"]
    function _twoSlotTemplate() internal pure returns (Template memory t) {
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
        // default template 0 (bool) has a single slot: 0 or 2 params is rejected, 1 is accepted.
        vm.expectRevert(IRealityETHErrors.ParamsLengthMismatch.selector);
        _ask(0, _none(), _none(), arb, 30, 0, 0);

        string[] memory two = new string[](2);
        two[0] = "Alice";
        two[1] = "Bob";
        vm.expectRevert(IRealityETHErrors.ParamsLengthMismatch.selector);
        _ask(0, two, _none(), arb, 30, 0, 0);

        // a two-slot template needs exactly two params.
        uint256 id = rc.createTemplate(_twoSlotTemplate());
        bytes32 qid = _ask(id, two, _none(), arb, 30, 0, 0);
        assertTrue(qid != bytes32(0));
        vm.expectRevert(IRealityETHErrors.ParamsLengthMismatch.selector);
        _ask(id, _one("Alice"), _none(), arb, 30, 0, 0);
    }

    // ---- answer validation --------------------------------------------------

    function test_bool_answer_validation() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0); // in-range
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 2}(qid, bytes32(uint256(2)), 0); // out of {0,1}
    }

    function test_invalid_and_too_soon_allowed_on_default() public {
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 1}(qid, INVALID, 0); // always acceptable
        // bool default has hasAnsweredTooSoon = true, so the too-soon sentinel is accepted
        rc.submitAnswer{value: 2}(qid, TOO_SOON, 0);
        assertEq(rc.questions(qid).bond, 2, "too-soon sentinel recorded as the answer");
    }

    function test_too_soon_banned_when_template_opts_out() public {
        // a custom template with hasAnsweredTooSoon = false still bans the sentinel
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.Bool, _none()));
        bytes32 qid = _ask(id, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 1}(qid, TOO_SOON, 0);
    }

    // outcomes supplied at ask time
    function test_single_select_ask_time_outcomes() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _none()));
        bytes32 qid = _ask(id, _one("Favourite colour?"), _rgb(), arb, 30, 0, 0);
        assertEq(uint256(rc.questions(qid).outcomeCount), 3);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(2)), 0); // index 2 = Blue
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 2}(qid, bytes32(uint256(3)), 0); // no such outcome
    }

    // outcomes preset in the template (gas-saving default), asker passes none
    function test_single_select_template_default_outcomes() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _rgb()));
        bytes32 qid = _ask(id, _one("Favourite colour?"), _none(), arb, 30, 0, 0);
        assertEq(uint256(rc.questions(qid).outcomeCount), 3);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(0)), 0); // Red
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 2}(qid, bytes32(uint256(3)), 0);
    }

    // ---- assertion type -----------------------------------------------------

    function test_assertion_answer_validation() public {
        uint256 id = rc.createTemplate(_assertionTemplate(false));
        bytes32 qid = _ask(id, _one("Did it happen?"), _none(), arb, 30, 0, 0);
        // 0 ("no") is not a valid answer
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(0)), 0);
        // nor any other value
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(2)), 0);
        // only 1 ("true") is accepted
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0);
        assertEq(rc.questions(qid).bond, 1, "true recorded");
        // INVALID is always accepted
        rc.submitAnswer{value: 2}(qid, INVALID, 0);
    }

    function test_assertion_too_soon_gated() public {
        // too-soon off: the sentinel is banned
        uint256 off = rc.createTemplate(_assertionTemplate(false));
        bytes32 qoff = _ask(off, _one("Did it happen?"), _none(), arb, 30, 0, 0);
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 1}(qoff, TOO_SOON, 0);
        // too-soon on: the sentinel is accepted
        uint256 on = rc.createTemplate(_assertionTemplate(true));
        bytes32 qon = _ask(on, _one("Did it happen?"), _none(), arb, 30, 0, 0);
        rc.submitAnswer{value: 1}(qon, TOO_SOON, 0);
    }

    // ---- ask-time outcome validation ---------------------------------------

    function test_ask_outcomes_rejected_for_nonselect() public {
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(0, _one("Will it rain?"), _rgb(), arb, 30, 0, 0); // bool + outcomes
    }

    function test_ask_outcomes_required_for_select() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _none()));
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Colour?"), _none(), arb, 30, 0, 0); // select, none supplied, none preset
    }

    function test_ask_outcomes_rejected_when_template_presets() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _rgb()));
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Colour?"), _rgb(), arb, 30, 0, 0); // can't supply when preset
    }

    // ---- template validation ------------------------------------------------

    function test_template_validation_rejects_bad() public {
        string[] memory none = _none();
        // decimals set on a non-Uint type
        vm.expectRevert(IRealityETHErrors.TemplateDecimalsInvalid.selector);
        rc.createTemplate(
            Template(
                AnswerType.Bool, 5, false, false, false, false, false, false, address(0), 0, _one(""), none, "", "", ""
            )
        );
        // decimals above the max (63) on a Uint type
        vm.expectRevert(IRealityETHErrors.TemplateDecimalsInvalid.selector);
        rc.createTemplate(
            Template(
                AnswerType.Uint, 64, false, false, false, false, false, false, address(0), 0, _one(""), none, "", "", ""
            )
        );
        // outcomes on a non-select template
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
        // preset value on a field flagged unused (hasLang=false but lang set)
        vm.expectRevert(IRealityETHErrors.TemplateFieldInvalid.selector);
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
                none,
                "",
                "",
                "en"
            )
        );
        // empty title
        vm.expectRevert(IRealityETHErrors.TemplateTitleRequired.selector);
        rc.createTemplate(
            Template(
                AnswerType.Bool, 0, false, false, false, false, false, false, address(0), 0, none, none, "", "", ""
            )
        );
    }

    // decimals == MAX_DECIMALS (63) is the largest accepted value for a Uint template
    function test_uint_decimals_boundary_accepted() public {
        uint256 id = rc.createTemplate(
            Template(
                AnswerType.Uint,
                63,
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
        assertEq(uint256(rc.getTemplate(id).decimals), 63);
    }

    // a select template with no preset outcomes is now valid (asker supplies per question)
    function test_select_template_without_outcomes_is_valid() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _none()));
        assertEq(uint256(rc.getTemplate(id).answerType), uint256(AnswerType.SingleSelect));
        assertEq(rc.getTemplate(id).outcomes.length, 0);
    }

    // ---- arbitrator: template default vs ask-time override ------------------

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

    function test_arbitrator_from_template_not_stored() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, false, 0));
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0); // inherit arbitrator
        assertEq(rc.getArbitrator(qid), arb); // effective = template's
        assertEq(rc.questions(qid).arbitrator, address(0)); // per-question slot left unwritten
    }

    function test_arbitrator_from_template_authorizes() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, false, 0));
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(1)), 0);
        // onlyArbitrator resolves via the template, so the template arbitrator can drive arbitration
        vm.prank(arb);
        rc.notifyOfArbitrationRequest(qid, address(this), 0);
        vm.prank(arb);
        rc.submitAnswerByArbitrator(qid, bytes32(uint256(0)), address(this));
        assertEq(rc.getFinalAnswer(qid), bytes32(uint256(0)));
    }

    function test_arbitrator_asker_supplied_is_stored() public {
        uint256 id = rc.createTemplate(_boolTemplate(false, address(0), false, 0)); // template leaves it open
        bytes32 qid = _ask(id, _one("Q?"), _none(), arb, 30, 0, 0);
        assertEq(rc.getArbitrator(qid), arb);
        assertEq(rc.questions(qid).arbitrator, arb); // stored per-question
    }

    function test_arbitrator_override_conflict_reverts() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, false, 0));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        _ask(id, _one("Q?"), _none(), address(0xBEEF), 30, 0, 0); // can't override a fixed arbitrator
    }

    // ---- minBond: template default vs ask-time override ---------------------

    function test_minbond_from_template_enforced_not_stored() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, true, 1000));
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0); // inherit minBond
        assertEq(rc.getMinBond(qid), 1000); // effective = template's
        assertEq(rc.questions(qid).minBond, 0); // per-question slot left unwritten
        // the template minBond is enforced on the first answer
        vm.expectRevert(IRealityETHErrors.BondMustExceedTheMinimum.selector);
        rc.submitAnswer{value: 999}(qid, bytes32(uint256(1)), 0);
        rc.submitAnswer{value: 1000}(qid, bytes32(uint256(1)), 0); // meets the minimum
    }

    function test_minbond_override_conflict_reverts() public {
        uint256 id = rc.createTemplate(_boolTemplate(true, arb, true, 1000));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", address(0), 30, 0, 0, 5)); // can't override a fixed minBond
    }

    // the flags let a template FIX a field to zero (which plain 0=inherit could not express)

    function test_template_can_fix_arbitrator_to_zero() public {
        // arbitratorFromTemplate = true with arbitrator == address(0): "no arbitrator, and nobody may add one"
        uint256 id = rc.createTemplate(_boolTemplate(true, address(0), false, 0));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        _ask(id, _one("Q?"), _none(), arb, 30, 0, 0); // asker may not supply one
        bytes32 qid = _ask(id, _one("Q?"), _none(), address(0), 30, 0, 0);
        assertEq(rc.getArbitrator(qid), address(0));
    }

    function test_template_can_fix_minbond_to_zero() public {
        // minBondFromTemplate = true with minBond == 0: "no minimum bond, and the asker may not set one"
        uint256 id = rc.createTemplate(_boolTemplate(false, arb, true, 0));
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", arb, 30, 0, 0, 5)); // asker may not set a minimum
        bytes32 qid = _ask(id, _one("Q?"), _none(), arb, 30, 0, 0);
        assertEq(rc.getMinBond(qid), 0);
    }

    function test_create_rejects_arbitrator_set_without_from_template_flag() public {
        // arbitratorFromTemplate = false means the arbitrator is per-question; a value stored in the
        // template would be silently ignored, so it must be left at the default.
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
        // minBondFromTemplate = false means minBond is per-question; a value stored in the template would
        // be silently ignored, so it must be left at the default.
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

    // --- isProposedAnswerValid: read-only mirror of the answer-submission validity check ---

    function test_isProposedAnswerValid_bool_and_sentinels() public {
        // Default template 0 is Bool and opts into the too-soon sentinel.
        bytes32 qid = _ask(0, _one("Will it rain?"), _none(), arb, 30, 0, 0);
        assertTrue(rc.isProposedAnswerValid(qid, bytes32(uint256(0))), "0 valid for bool");
        assertTrue(rc.isProposedAnswerValid(qid, bytes32(uint256(1))), "1 valid for bool");
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(2))), "2 invalid for bool");
        assertTrue(rc.isProposedAnswerValid(qid, INVALID), "INVALID always valid");
        assertTrue(rc.isProposedAnswerValid(qid, TOO_SOON), "too-soon valid when template opts in");

        // A submission the getter rejects actually reverts with the same validity error.
        vm.expectRevert(IRealityETHErrors.AnswerNotAllowedForTemplate.selector);
        rc.submitAnswer{value: 1}(qid, bytes32(uint256(2)), 0);
    }

    function test_isProposedAnswerValid_single_select_and_banned_too_soon() public {
        uint256 sid = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _none()));
        bytes32 sqid = _ask(sid, _one("Colour?"), _rgb(), arb, 30, 0, 0);
        assertTrue(rc.isProposedAnswerValid(sqid, bytes32(uint256(2))), "last outcome index valid");
        assertFalse(rc.isProposedAnswerValid(sqid, bytes32(uint256(3))), "index past outcomes invalid");

        // _selectTemplate leaves hasAnsweredTooSoon false, so the sentinel is rejected.
        uint256 nid = rc.createTemplate(_selectTemplate(AnswerType.Bool, _none()));
        bytes32 nqid = _ask(nid, _one("Q?"), _none(), arb, 30, 0, 0);
        assertFalse(rc.isProposedAnswerValid(nqid, TOO_SOON), "too-soon rejected when template opts out");
        assertTrue(rc.isProposedAnswerValid(nqid, INVALID), "INVALID still valid");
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

    function test_multiselect_outcomes_capped_at_250() public {
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.MultipleSelect, _none()));

        // 251 ask-time outcomes is rejected; 250 is the max for a bitmask answer type.
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Pick?"), _outcomes(251), arb, 30, 0, 0);

        bytes32 qid = _ask(id, _one("Pick?"), _outcomes(250), arb, 30, 0, 0);

        // "all 250 selected" (2**250 - 1) is a valid answer, distinct from the sentinels at the top.
        bytes32 allSelected = bytes32((uint256(1) << 250) - 1);
        assertTrue(rc.isProposedAnswerValid(qid, allSelected), "all-selected mask is valid");
        assertTrue(allSelected != INVALID && allSelected != TOO_SOON, "mask is distinct from the sentinels");
        // A bit at/above the outcome count is rejected.
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(1) << 250)), "bit 250 is out of range");

        // Submitting the all-selected mask records it as the real answer, not as INVALID.
        rc.submitAnswer{value: 1}(qid, allSelected, 0);
        assertEq(rc.questions(qid).bestAnswer, allSelected, "all-selected recorded as the answer, not INVALID");
    }

    function test_singleselect_outcomes_capped_at_250() public {
        // SingleSelect shares the 250 cap for consistency (its index answers never approach the sentinels).
        uint256 id = rc.createTemplate(_selectTemplate(AnswerType.SingleSelect, _none()));
        vm.expectRevert(IRealityETHErrors.OutcomesInvalid.selector);
        _ask(id, _one("Pick?"), _outcomes(251), arb, 30, 0, 0);
        bytes32 qid = _ask(id, _one("Pick?"), _outcomes(250), arb, 30, 0, 0);
        assertTrue(rc.isProposedAnswerValid(qid, bytes32(uint256(249))), "index 249 valid");
        assertFalse(rc.isProposedAnswerValid(qid, bytes32(uint256(250))), "index 250 out of range");
    }

    // --- reopenQuestion across the template-defined / question-defined field combinations ---

    // A reopenable Bool template (opts into the too-soon sentinel) with the arbitrator/minBond either
    // fixed by the template or left to the asker.
    function _reopenableTemplate(bool arbFromTpl, address tArb, bool minBondFromTpl, uint256 tMin)
        internal
        pure
        returns (Template memory)
    {
        return Template(
            AnswerType.Bool,
            0,
            true, // hasAnsweredTooSoon -> can be settled too soon -> reopenable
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
        rc.submitAnswer{value: bond}(qid, TOO_SOON, 0);
        vm.warp(block.timestamp + 31); // past the 30s timeout
        assertTrue(rc.isSettledTooSoon(qid), "precondition: settled too soon");
    }

    // For each of the 4 combinations, create a template, ask (passing 0/empty for template-fixed fields
    // and the chosen value for question-fixed ones, exactly as the ask API requires), settle it too soon,
    // then reopen with the same args and assert the reopened question carries the same effective config.
    function _checkReopenCombo(bool arbFromTpl, bool minBondFromTpl) internal {
        address tArb = address(0xABCD); // template-fixed arbitrator
        address qArb = address(0xBEEF); // question-supplied arbitrator
        uint256 tMin = 50; // template-fixed minBond
        uint256 qMin = 20; // question-supplied minBond

        uint256 id = rc.createTemplate(_reopenableTemplate(arbFromTpl, tArb, minBondFromTpl, tMin));

        address argArb = arbFromTpl ? address(0) : qArb; // 0 for template-fixed, value for question-fixed
        uint256 argMin = minBondFromTpl ? 0 : qMin;
        address effArb = arbFromTpl ? tArb : qArb;
        uint256 effMin = minBondFromTpl ? tMin : qMin;

        bytes32 qid = rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", argArb, 30, 0, 0, argMin));
        assertEq(rc.getArbitrator(qid), effArb, "ask: effective arbitrator");
        assertEq(rc.getMinBond(qid), effMin, "ask: effective minBond");

        _settleTooSoon(qid, effMin == 0 ? 1 : effMin);

        // Reopen with the identical args (new nonce) must succeed and reproduce the same effective config.
        bytes32 rqid =
            rc.reopenQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", argArb, 30, 0, 1, argMin), qid);
        assertTrue(rqid != qid && rqid != bytes32(0), "reopened to a fresh question");
        assertEq(rc.getArbitrator(rqid), effArb, "reopen: effective arbitrator preserved");
        assertEq(rc.getMinBond(rqid), effMin, "reopen: effective minBond preserved");
    }

    function test_reopen_handles_all_template_question_combos() public {
        _checkReopenCombo(false, false); // both question-defined
        _checkReopenCombo(true, false); // template arbitrator, question minBond
        _checkReopenCombo(false, true); // question arbitrator, template minBond
        _checkReopenCombo(true, true); // both template-defined
    }

    // For a template-fixed field the reopener must pass the override value (0), exactly as at ask time --
    // passing the effective template value is rejected, same as the ask-time OverrideNotAllowed guard.
    // Reopening carries the settled-too-soon question's bounty to the new question, and logs it so the
    // per-question bounty stays reconstructable from events.
    function test_reopen_logs_carried_over_bounty() public {
        uint256 id = rc.createTemplate(_reopenableTemplate(false, address(0), false, 0));
        bytes32 qid = rc.askQuestion{value: 500}(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", arb, 30, 0, 0, 0));
        _settleTooSoon(qid, 1);

        vm.recordLogs();
        bytes32 rqid = rc.reopenQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", arb, 30, 0, 1, 0), qid);

        assertEq(rc.getBounty(rqid), 500, "carried-over bounty on the reopened question");
        assertEq(rc.getBounty(qid), 0, "old question's bounty consumed");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("LogFundAnswerBounty(bytes32,uint256,uint256,address)");
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == sig && logs[i].topics[1] == rqid) {
                (uint256 added, uint256 total) = abi.decode(logs[i].data, (uint256, uint256));
                if (added == 500 && total == 500) found = true;
            }
        }
        assertTrue(found, "LogFundAnswerBounty emitted for the carried-over bounty on the new question");
    }

    function test_reopen_template_fixed_arbitrator_rejects_effective_value() public {
        uint256 id = rc.createTemplate(_reopenableTemplate(true, address(0xABCD), false, 0));
        bytes32 qid = rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", address(0), 30, 0, 0, 0));
        _settleTooSoon(qid, 1);

        // Passing the effective template arbitrator (not 0) does not match the stored per-question slot.
        vm.expectRevert(IRealityETHErrors.ArbitratorMismatch.selector);
        rc.reopenQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", address(0xABCD), 30, 0, 1, 0), qid);
    }

    // --- Asker-supplied description/category/lang (template tri-state: enabled but not preset) ---

    event LogNewQuestionMetadata(bytes32 indexed questionId, string description, string category, string lang);

    // A template that enables all three metadata fields but presets none, so the asker supplies them.
    function _askerMetaTemplate() internal pure returns (Template memory) {
        return Template(
            AnswerType.Bool, 0, false, true, true, true, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
    }

    function test_asker_metadata_committed_and_emitted() public {
        uint256 id = rc.createTemplate(_askerMetaTemplate());
        string[] memory params = _one("Will it rain?");
        // questionId (topic1) is unknown ahead of time, so check the data only.
        vm.expectEmit(false, false, false, true);
        emit LogNewQuestionMetadata(bytes32(0), "A fuller description", "weather", "fr");
        bytes32 qid = rc.askQuestion(
            AskQuestionArgs(id, params, _none(), "A fuller description", "weather", "fr", arb, 30, 0, 0, 0)
        );
        bytes32 expected =
            keccak256(abi.encode(id, uint32(0), params, _none(), "A fuller description", "weather", "fr"));
        assertEq(rc.getContentHash(qid), expected, "asker metadata is committed in the content hash");
    }

    function test_asker_metadata_rejected_when_preset() public {
        // The template presets a description, so the asker may not supply one too.
        Template memory t = _askerMetaTemplate();
        t.description = "fixed by the template";
        uint256 id = rc.createTemplate(t);
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "asker tries to override", "", "", arb, 30, 0, 0, 0));
    }

    function test_asker_metadata_rejected_when_field_unused() public {
        // hasLang is false on this template, so supplying a language is rejected.
        Template memory t = Template(
            AnswerType.Bool, 0, false, true, false, false, false, false, address(0), 0, _one(""), _none(), "", "", ""
        );
        uint256 id = rc.createTemplate(t);
        vm.expectRevert(IRealityETHErrors.OverrideNotAllowed.selector);
        rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "en", arb, 30, 0, 0, 0));
    }

    function test_empty_metadata_emits_no_event() public {
        uint256 id = rc.createTemplate(_askerMetaTemplate());
        vm.recordLogs();
        rc.askQuestion(AskQuestionArgs(id, _one("Q?"), _none(), "", "", "", arb, 30, 0, 0, 0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("LogNewQuestionMetadata(bytes32,string,string,string)");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != sig, "no metadata event when all fields are empty");
        }
    }
}
