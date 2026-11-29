// SPDX-License-Identifier: GPL-3.0-only

pragma solidity ^0.8.20;

import {IERC20} from "./interfaces/IERC20.sol";
import {IRealityETHCore_ERC20} from "./interfaces/IRealityETHCore_ERC20.sol";
import {BalanceHolder_ERC20} from "./BalanceHolder_ERC20.sol";
import {AnswerType, Template, BondTier, AskQuestionArgs} from "./RealityETHTypes.sol";

// solhint-disable-next-line contract-name-camelcase
contract RealityETH_ERC20_v4_0 is BalanceHolder_ERC20, IRealityETHCore_ERC20 {
    address private constant NULL_ADDRESS = address(0);

    // History hash when no history is created, or history has been cleared
    bytes32 private constant NULL_HASH = bytes32(0);

    // An uninitialized finalizeTs for a question will indicate an unanswered question.
    uint32 private constant UNANSWERED = 0;

    // Proportion withheld when you claim an earlier bond.
    uint256 private constant BOND_CLAIM_FEE_PROPORTION = 40; // One 40th ie 2.5%

    // Special value for a question answered too soon: bytes32(-2). As a user-submitted answer it is
    // accepted only when the template opts in via hasAnsweredTooSoon. (bytes32(-1), "invalid", is below.)
    bytes32 private constant UNRESOLVED_ANSWER = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe;

    // Special value representing an invalid question. bytes32(-1). Always an acceptable answer.
    bytes32 private constant INVALID = 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff;

    // Max number of decimals for a uint256 answer, typically 0 or 18
    uint8 private constant MAX_DECIMALS = 63;

    // Max outcomes for a select template (SingleSelect or MultipleSelect). The binding reason is
    // MultipleSelect, whose answer is a bitmask: with N outcomes the largest valid answer is 2**N - 1, so
    // capping N at 250 keeps every valid mask well below the reserved sentinels at the top of the value
    // space (INVALID = 2**256-1, too-soon = 2**256-2), leaving headroom for more sentinels in future
    // versions without a valid answer ever colliding. A SingleSelect answer is a plain index that never
    // approaches the sentinels, but shares the cap for consistency.
    uint256 private constant MAX_SELECT_OUTCOMES = 250;

    // Fees that would otherwise be burned are credited here.
    address public treasury;

    uint256 private nextTemplateID = 0;
    mapping(uint256 templateId => Template template) internal templateRegistry;
    // Optional custom settings for fee and timeout depending on bond tier
    mapping(uint256 templateId => BondTier[] bondTiers) internal templateBondTiers;

    mapping(bytes32 questionId => Question question) internal _questions;
    mapping(bytes32 questionId => Claim claim) public questionClaims;
    mapping(bytes32 reopenedQuestionId => bytes32 replacementQuestionId) public reopenedQuestions;
    mapping(bytes32 questionId => bool isReopener) public reopenerQuestions;

    modifier onlyArbitrator(bytes32 questionId) {
        if (msg.sender != _arbitratorOf(questionId)) revert MsgSenderMustBeArbitrator();
        _;
    }

    modifier stateAny() {
        _;
    }

    modifier stateNotCreated(bytes32 questionId) {
        if (_questions[questionId].timeout != 0) revert QuestionMustNotExist();
        _;
    }

    // A question exists once it has been created; timeout is always > 0 for a created question and 0
    // otherwise, so it is the existence marker. Getters use this to avoid returning defaults (or a
    // template-0-derived value) for a question that was never asked.
    modifier questionMustExist(bytes32 questionId) {
        if (_questions[questionId].timeout == 0) revert QuestionMustExist();
        _;
    }

    modifier stateOpen(bytes32 questionId) {
        if (_questions[questionId].timeout == 0) revert QuestionMustExist();
        if (_questions[questionId].isPendingArbitration) revert QuestionMustNotBePendingArbitration();
        uint32 finalizeTs = _questions[questionId].finalizeTs;
        // forge-lint: disable-next-line(block-timestamp, unsafe-typecast) -- safe until 2106
        if (finalizeTs != UNANSWERED && finalizeTs <= uint32(block.timestamp)) {
            revert FinalizationDeadlineMustNotHavePassed();
        }
        uint32 openingTs = _questions[questionId].openingTs;
        // forge-lint: disable-next-line(block-timestamp, unsafe-typecast) -- safe until 2106
        if (openingTs != 0 && openingTs > uint32(block.timestamp)) revert OpeningDateMustHavePassed();
        _;
    }

    modifier statePendingArbitration(bytes32 questionId) {
        if (!_questions[questionId].isPendingArbitration) revert QuestionMustBePendingArbitration();
        _;
    }

    modifier stateOpenOrPendingArbitration(bytes32 questionId) {
        if (_questions[questionId].timeout == 0) revert QuestionMustExist();
        uint32 finalizeTs = _questions[questionId].finalizeTs;
        // forge-lint: disable-next-line(block-timestamp, unsafe-typecast) -- safe until 2106
        if (finalizeTs != UNANSWERED && finalizeTs <= uint32(block.timestamp)) {
            revert FinalizationDeadlineMustNotHavePassed();
        }
        uint32 openingTs = _questions[questionId].openingTs;
        // forge-lint: disable-next-line(block-timestamp, unsafe-typecast) -- safe until 2106
        if (openingTs != 0 && openingTs > uint32(block.timestamp)) revert OpeningDateMustHavePassed();
        _;
    }

    modifier stateFinalized(bytes32 questionId) {
        if (!isFinalized(questionId)) revert QuestionMustBeFinalized();
        _;
    }

    modifier previousBondMustNotBeatMaxPrevious(bytes32 questionId, uint256 maxPrevious) {
        if (maxPrevious > 0) {
            if (_questions[questionId].bond > maxPrevious) revert BondMustExceedMaxPrevious();
        }
        _;
    }

    /// @notice Constructor: records the token and treasury and seeds the initial default templates.
    /// @dev Seeds the generalized default templates for the standard question types (see createInitialTemplates).
    constructor(IERC20 _token, address _treasury) {
        // Two supported deployment paths: a direct deployment passes the token (and treasury) here, set
        // once at construction; a clone template passes the zero address and each clone's token is set
        // afterwards via setToken (reverting once set), with the treasury set by setTreasury just before.
        token = _token;
        treasury = _treasury;
        createInitialTemplates();
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function createInitialTemplates() public {
        if (nextTemplateID != 0) revert TemplatesAlreadyCreated();
        // Defaults:
        // 0 bool, 1 uint, 2 single-select, 3 multiple-select, 4 datetime, 5 hash, 6 assertion
        string[] memory titleOnly = new string[](1); // one "" interpolation slot
        string[] memory noOutcomes = new string[](0); // outcomes inapplicable or per-question
        createTemplate(
            Template(
                AnswerType.Bool,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.Uint,
                18,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.SingleSelect,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.MultipleSelect,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.Datetime,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.Hash,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
        createTemplate(
            Template(
                AnswerType.Assertion,
                0,
                true,
                false,
                false,
                true,
                false,
                false,
                address(0),
                0,
                titleOnly,
                noOutcomes,
                "",
                "",
                "en"
            )
        );
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function setTreasury(address _treasury) public {
        // Only in the pre-init window (before the token is set); the factory calls this just before
        // setToken, so a clone's treasury is fixed in the same transaction it is created.
        if (address(token) != address(0)) revert TokenCanOnlyBeInitializedOnce();
        treasury = _treasury;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    // The token (set here or in the constructor) must be a standard, well-behaved ERC20:
    //  - an exact 1:1 transfer -- no fee-on-transfer / deflationary behaviour, since bonds and bounties
    //    are credited by the amount requested, not the amount actually received, so a token that delivers
    //    less would leave the contract under-collateralised;
    //  - no rebasing / elastic balances (a changing balance breaks the internal bond accounting);
    //  - no transfer hooks or callbacks (ERC777-style), which open reentrancy;
    //  - a transfer/transferFrom that returns a bool.
    // Its maximum issuance must also leave ample headroom below 2**256: the bond-tier fee math scales a
    // bond by up to 10000 (two percentage factors), so a single bond must stay under ~2**256/10000
    // (~1.16e73 base units) or the arithmetic reverts. Every real token is many orders of magnitude below
    // this (and well below, e.g., Uniswap V2's uint112 reserve cap); a pathological huge-supply token is
    // out of scope -- it fails safe by reverting, never by losing funds.
    function setToken(IERC20 _token) public {
        if (address(token) != address(0)) revert TokenCanOnlyBeInitializedOnce();
        token = _token;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function createTemplate(Template memory template) public stateAny returns (uint256) {
        return _createTemplate(template);
    }

    function _createTemplate(Template memory template) internal returns (uint256 id) {
        _validateTemplate(template);
        id = nextTemplateID;
        templateRegistry[id] = template;
        emit LogNewTemplate(id, msg.sender);
        nextTemplateID = id + 1;
        return id;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getTemplate(uint256 templateId) external view returns (Template memory) {
        if (templateId >= nextTemplateID) revert TemplateMustExist();
        return templateRegistry[templateId];
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function createTemplate(Template memory template, BondTier[] calldata tiers) public stateAny returns (uint256 id) {
        // Bond tiers need minBond > 0 at ask time; a template that fixes minBond to 0 while defining tiers
        // could never be asked, so reject it rather than create a dead template.
        if (tiers.length != 0 && template.minBondFromTemplate && template.minBond == 0) {
            revert MinBondRequiredForBondTiers();
        }
        id = _createTemplate(template);
        _validateBondTiers(tiers);
        // Copy calldata struct array to storage.
        BondTier[] storage stored = templateBondTiers[id];
        for (uint256 i = 0; i < tiers.length; i++) {
            stored.push(tiers[i]);
        }
        return id;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getTemplateBondTiers(uint256 templateId) external view returns (BondTier[] memory) {
        if (templateId >= nextTemplateID) revert TemplateMustExist();
        return templateBondTiers[templateId];
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getBondTiers(bytes32 questionId)
        external
        view
        questionMustExist(questionId)
        returns (BondTier[] memory out)
    {
        BondTier[] storage tiers = templateBondTiers[_questions[questionId].templateId];
        out = new BondTier[](tiers.length + 1);
        out[0] = BondTier(100, 100, 0); // the implicit base tier at minBond
        for (uint256 i = 0; i < tiers.length; i++) {
            out[i + 1] = tiers[i];
        }
        return out;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getTemplateForQuestion(bytes32 questionId)
        external
        view
        questionMustExist(questionId)
        returns (Template memory)
    {
        return templateRegistry[_questions[questionId].templateId];
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getBondSettingsForValue(bytes32 questionId, uint256 value)
        external
        view
        returns (uint256 bond, uint256 fee, uint256 timeoutPct, uint32 effectiveTimeout)
    {
        (bond, fee, timeoutPct) = _applyBondTiers(questionId, value);
        effectiveTimeout = _effectiveTimeout(questionId, timeoutPct);
        return (bond, fee, timeoutPct, effectiveTimeout);
    }

    // The fee% and timeout% that apply to an already-derived bond: the highest tier whose bond threshold
    // the bond meets, else the implicit base tier (0% fee, 100% timeout). This recovers the same
    // percentages _applyBondTiers assigned when the answer was stored, so callers can look them up after
    // the fact from the stored bond alone (e.g. cancelArbitration).
    function _tierPctsForBond(bytes32 questionId, uint256 bond)
        internal
        view
        returns (uint256 feePct, uint256 timeoutPct)
    {
        timeoutPct = 100; // implicit base tier [100, 100, 0]
        BondTier[] storage tiers = templateBondTiers[_questions[questionId].templateId];
        if (tiers.length == 0) {
            return (0, timeoutPct);
        }
        uint256 minBond = _minBondOf(questionId);
        uint256 n = tiers.length;
        for (uint256 i = 0; i < n; i++) {
            // Each tier's threshold is a percentage of minBond; adopt the highest one the bond reaches.
            if (bond * 100 >= minBond * tiers[i].bondThresholdPct) {
                feePct = tiers[i].feePct;
                timeoutPct = tiers[i].timeoutPct;
            } else {
                break;
            }
        }
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getAnswerFeeForBond(bytes32 questionId, uint256 targetBond)
        external
        view
        questionMustExist(questionId)
        returns (uint256 fee)
    {
        (uint256 feePct,) = _tierPctsForBond(questionId, targetBond);
        // Round the fee UP. The caller sends value = targetBond + fee, and submission reconstructs the
        // bond as value * 100 / (100 + feePct) (floored); flooring the fee here too would make that land
        // one short, so a caller targeting the exact minimum bond would revert. Over-paying by <1 is dust.
        return (targetBond * feePct + 99) / 100;
    }

    // Validate bond tiers, up to 255 tiers may be defined.
    // Implicitly start at 100% of minBond, 100% of original timeout, 0% fee.
    // Threshold must increase each time.
    // Fee and timeout must increase or stay the same each time.
    // Max fee is 100% of bond.
    // Timeout (as percent of original) is uncapped (but will be clamped at 365 days when applied)
    function _validateBondTiers(BondTier[] calldata tiers) internal pure {
        uint256 n = tiers.length;
        if (n > 255) revert BondTiersInvalid();
        uint32 prevThreshold = 100; // implicit first tier is [100, 100, 0] at minBond
        uint16 prevTimeout = 100;
        uint8 prevFee = 0;
        for (uint256 i = 0; i < n; i++) {
            if (tiers[i].bondThresholdPct <= prevThreshold) revert BondTiersInvalid();
            if (tiers[i].timeoutPct < prevTimeout) revert BondTiersInvalid();
            if (tiers[i].feePct < prevFee) revert BondTiersInvalid();
            if (tiers[i].feePct > 100) revert BondTiersInvalid();
            prevThreshold = tiers[i].bondThresholdPct;
            prevTimeout = tiers[i].timeoutPct;
            prevFee = tiers[i].feePct;
        }
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function questions(bytes32 questionId) external view returns (Question memory) {
        return _questions[questionId];
    }

    function _validateTemplate(Template memory template) internal pure {
        if (template.titleParts.length == 0) revert TemplateTitleRequired();
        bool isSelect =
            template.answerType == AnswerType.SingleSelect || template.answerType == AnswerType.MultipleSelect;
        if (isSelect) {
            // Outcomes are optional in the template: an empty set means the asker supplies them per question;
            // a non-empty set is a gas-saving default shared by every question on this template.
            if (template.outcomes.length > MAX_SELECT_OUTCOMES) revert TemplateOutcomesInvalid();
        } else if (template.outcomes.length != 0) {
            revert TemplateOutcomesInvalid();
        }
        if (template.answerType == AnswerType.Uint) {
            if (template.decimals > MAX_DECIMALS) revert TemplateDecimalsInvalid();
        } else if (template.decimals != 0) {
            revert TemplateDecimalsInvalid();
        }
        // tri-state: a field flagged unused must not carry a preset string
        if (!template.hasDescription && bytes(template.description).length != 0) revert TemplateFieldInvalid();
        if (!template.hasCategory && bytes(template.category).length != 0) revert TemplateFieldInvalid();
        if (!template.hasLang && bytes(template.lang).length != 0) revert TemplateFieldInvalid();
        // arbitrator / minBond are read only when their FromTemplate flag is set; storing a value with the
        // flag off would be silently ignored, so require the default (mirrors the unused-field rules above).
        if (!template.arbitratorFromTemplate && template.arbitrator != address(0)) revert TemplateFieldInvalid();
        if (!template.minBondFromTemplate && template.minBond != 0) revert TemplateFieldInvalid();
    }

    // We store the number of outcomes so we can sanity-check the answers.
    // Outcomes can be set in either the template or the question depending on template settings.
    function _resolveOutcomeCount(uint256 templateId, string[] memory outcomes) internal view returns (uint256) {
        Template storage t = templateRegistry[templateId];
        bool isSelect = t.answerType == AnswerType.SingleSelect || t.answerType == AnswerType.MultipleSelect;
        if (!isSelect) {
            if (outcomes.length != 0) revert OutcomesInvalid();
            return 0;
        }
        if (t.outcomes.length != 0) {
            // template presets the outcomes; the asker must not also supply them
            if (outcomes.length != 0) revert OutcomesInvalid();
            return t.outcomes.length;
        }
        if (outcomes.length == 0 || outcomes.length > MAX_SELECT_OUTCOMES) revert OutcomesInvalid();
        return outcomes.length;
    }

    // Count the interpolation slots ("") in the title so we can sanity-check interpolation
    function _titleSlotCount(uint256 templateId) internal view returns (uint256 slots) {
        string[] storage parts = templateRegistry[templateId].titleParts;
        uint256 n = parts.length;
        for (uint256 i = 0; i < n; i++) {
            if (bytes(parts[i]).length == 0) slots++;
        }
        return slots;
    }

    // Arbitrator for a new question, fixed by template or supplied per-question.
    // Reverts if the template fixed it but the asker also supplied it.
    function _effectiveArbitrator(Template storage t, address supplied) internal view returns (address) {
        if (t.arbitratorFromTemplate) {
            if (supplied != address(0)) revert OverrideNotAllowed();
            return t.arbitrator;
        }
        return supplied;
    }

    // Effective minBond for a new question: the template's if it fixes one, else the ask-time override.
    function _effectiveMinBond(Template storage t, uint256 supplied) internal view returns (uint256) {
        if (t.minBondFromTemplate) {
            if (supplied != 0) revert OverrideNotAllowed();
            return t.minBond;
        }
        return supplied;
    }

    // Arbitrator for an existing question, fixed by template or supplied per-question.
    function _arbitratorOf(bytes32 questionId) internal view returns (address) {
        Template storage t = templateRegistry[_questions[questionId].templateId];
        return t.arbitratorFromTemplate ? t.arbitrator : _questions[questionId].arbitrator;
    }

    // minBond for an existing question, fixed by template or supplied per-question.
    function _minBondOf(bytes32 questionId) internal view returns (uint256) {
        Template storage t = templateRegistry[_questions[questionId].templateId];
        return t.minBondFromTemplate ? t.minBond : _questions[questionId].minBond;
    }

    // The on-chain commitment to a question's content: the template, opening time, and the
    // asker-supplied params/outcomes/description/category/lang. Shared by ask and reopen so the two
    // can never compute it differently.
    function _contentHash(
        uint256 templateId,
        uint32 openingTs,
        string[] memory params,
        string[] memory outcomes,
        string memory description,
        string memory category,
        string memory lang
    ) internal pure returns (bytes32) {
        // abi.encode (not encodePacked): the dynamic string[]/string fields cannot be packed unambiguously.
        return keccak256(abi.encode(templateId, openingTs, params, outcomes, description, category, lang));
    }

    // The asker may supply description/category/lang only for a field the template enables but leaves
    // unset (has* true, stored string empty). A preset or unused field must be left empty by the asker.
    function _validateAskerFields(
        uint256 templateId,
        string memory description,
        string memory category,
        string memory lang
    ) internal view {
        Template storage t = templateRegistry[templateId];
        if (bytes(description).length != 0 && !(t.hasDescription && bytes(t.description).length == 0)) {
            revert OverrideNotAllowed();
        }
        if (bytes(category).length != 0 && !(t.hasCategory && bytes(t.category).length == 0)) {
            revert OverrideNotAllowed();
        }
        if (bytes(lang).length != 0 && !(t.hasLang && bytes(t.lang).length == 0)) revert OverrideNotAllowed();
    }

    // Central question creation: resolves template defaults/overrides, derives the id, stores the
    // question, and emits. The bounty is `tokens`; the public wrapper pulls them via _deductTokensOrRevert.
    function _createQuestion(AskQuestionArgs calldata a, uint256 tokens) internal returns (bytes32) {
        if (a.templateId >= nextTemplateID) revert TemplateMustExist();
        // The asker must supply exactly one param per interpolation slot in the template title.
        if (a.params.length != _titleSlotCount(a.templateId)) revert ParamsLengthMismatch();
        _validateAskerFields(a.templateId, a.description, a.category, a.lang);
        address arbitrator = _effectiveArbitrator(templateRegistry[a.templateId], a.arbitrator);
        uint256 minBond = _effectiveMinBond(templateRegistry[a.templateId], a.minBond);
        // Bond tiers measure thresholds as a percentage of minBond, so they need a positive one.
        if (templateBondTiers[a.templateId].length != 0 && minBond == 0) revert MinBondRequiredForBondTiers();

        bytes32 contentHash =
            _contentHash(a.templateId, a.openingTs, a.params, a.outcomes, a.description, a.category, a.lang);
        bytes32 questionId = keccak256(
            abi.encodePacked(contentHash, arbitrator, a.timeout, minBond, address(this), msg.sender, a.nonce)
        );

        _askQuestion(questionId, a.templateId, contentHash, a.timeout, a.openingTs, tokens);

        // Store the question-specific overridable fields.
        // If it's already in the template we'll read it from there instead to avoid gas storage cost
        // Scoped to avoid stack-too-deep later
        {
            Template storage t = templateRegistry[a.templateId];
            if (!t.arbitratorFromTemplate && arbitrator != address(0)) {
                _questions[questionId].arbitrator = arbitrator;
            }
            if (!t.minBondFromTemplate && minBond != 0) {
                _questions[questionId].minBond = minBond;
            }
            uint256 outcomeCount = _resolveOutcomeCount(a.templateId, a.outcomes);
            if (outcomeCount != 0) {
                // forge-lint: disable-next-line(unsafe-typecast) -- outcome count is capped at 256
                _questions[questionId].outcomeCount = uint16(outcomeCount);
            }
        }

        // The stored question keeps only the content hash, so the raw params/outcomes go in the event.
        _emitNewQuestion(a, questionId, arbitrator, minBond);
        return questionId;
    }

    function _emitNewQuestion(AskQuestionArgs calldata a, bytes32 questionId, address arbitrator, uint256 minBond)
        internal
    {
        emit LogNewQuestion(
            questionId,
            msg.sender,
            a.templateId,
            a.params,
            a.outcomes,
            arbitrator,
            a.timeout,
            minBond,
            a.openingTs,
            a.nonce,
            block.timestamp
        );
        // Asker-supplied fields (committed in the content hash) travel in their own event so the main
        // one stays a fixed shape; emitted only when at least one is set.
        if (bytes(a.description).length != 0 || bytes(a.category).length != 0 || bytes(a.lang).length != 0) {
            emit LogNewQuestionMetadata(questionId, a.description, a.category, a.lang);
        }
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function askQuestionERC20(AskQuestionArgs calldata args, uint256 tokens)
        public
        returns (
            // stateNotCreated is enforced by the internal _askQuestion
            bytes32
        )
    {
        bytes32 questionId = _createQuestion(args, tokens);
        _deductTokensOrRevert(tokens);
        return questionId;
    }

    function _deductTokensOrRevert(uint256 tokens) internal {
        if (tokens == 0) {
            return;
        }

        uint256 bal = balanceOf[msg.sender];

        // Deduct any tokens you have in your internal balance first
        if (bal > 0) {
            if (bal >= tokens) {
                // forge-lint: disable-next-line(missing-events-access-control) -- internal balance spent paying a question/answer/bounty; emitted by LogNewQuestion / LogNewAnswer / LogFundAnswerBounty
                balanceOf[msg.sender] = bal - tokens;
                return;
            } else {
                tokens = tokens - bal;
                balanceOf[msg.sender] = 0;
            }
        }
        // Now we need to charge the rest from
        if (!token.transferFrom(msg.sender, address(this), tokens)) {
            revert TransferOfTokensFailedInsufficientApprovedBalance();
        }
        return;
    }

    function _askQuestion(
        bytes32 questionId,
        uint256 templateId,
        bytes32 contentHash,
        uint32 timeout,
        uint32 openingTs,
        uint256 tokens
    ) internal stateNotCreated(questionId) {
        // A timeout of 0 makes no sense, and we will use this to check existence
        if (timeout == 0) revert TimeoutMustBePositive();
        if (timeout >= 365 days) revert TimeoutMustBeLessThan365Days();

        _questions[questionId].contentHash = contentHash;
        _questions[questionId].openingTs = openingTs;
        _questions[questionId].timeout = timeout;
        // forge-lint: disable-next-line(unsafe-typecast) -- template ids are sequential and fit uint64
        _questions[questionId].templateId = uint64(templateId);
        // forge-lint: disable-next-line(unsafe-typecast) -- block.number fits uint64 on any real chain
        _questions[questionId].createdBlock = uint64(block.number);

        if (tokens > 0) {
            _questions[questionId].bounty = tokens;
            emit LogFundAnswerBounty(questionId, tokens, tokens, msg.sender);
        }
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function fundAnswerBountyERC20(bytes32 questionId, uint256 tokens) external stateOpen(questionId) {
        _questions[questionId].bounty = _questions[questionId].bounty + tokens;
        emit LogFundAnswerBounty(questionId, tokens, _questions[questionId].bounty, msg.sender);
        _deductTokensOrRevert(tokens);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function isProposedAnswerValid(bytes32 questionId, bytes32 answer)
        external
        view
        questionMustExist(questionId)
        returns (bool)
    {
        return _isAnswerValid(questionId, answer);
    }

    // The validity logic shared by _validateAnswer and the public isProposedAnswerValid getter. Pure
    // template check: it does not consider the question's state (open/finalized) or the bond.
    function _isAnswerValid(bytes32 questionId, bytes32 answer) internal view returns (bool) {
        // INVALID (0xff..ff) is always acceptable.
        if (answer == INVALID) {
            return true;
        }
        Question storage q = _questions[questionId];
        Template storage t = templateRegistry[q.templateId];
        // ANSWERED_TOO_SOON (0xff..fe) is a valid sentinel only when the template opts in.
        if (answer == UNRESOLVED_ANSWER) {
            return t.hasAnsweredTooSoon;
        }
        AnswerType answerType = t.answerType;
        if (answerType == AnswerType.Bool) {
            return uint256(answer) <= 1;
        } else if (answerType == AnswerType.Assertion) {
            // only "true"; INVALID and (if enabled) too-soon were already accepted above
            return uint256(answer) == 1;
        } else if (answerType == AnswerType.SingleSelect) {
            return uint256(answer) < q.outcomeCount;
        } else if (answerType == AnswerType.MultipleSelect) {
            // Bitmask over outcomes: reject any set bit at or above outcomeCount. outcomeCount is capped at
            // MAX_SELECT_OUTCOMES, below the reserved sentinels, so no valid mask collides with them.
            return (uint256(answer) >> q.outcomeCount) == 0;
        }
        // Uint / Datetime / Hash accept any bytes32.
        return true;
    }

    // Validate an answer against the question's template. Applied to every answer,
    // including arbitrator rulings (submitAnswerByArbitrator).
    function _validateAnswer(bytes32 questionId, bytes32 answer) internal view {
        if (!_isAnswerValid(questionId, answer)) revert AnswerNotAllowedForTemplate();
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function submitAnswerERC20(bytes32 questionId, bytes32 answer, uint256 maxPrevious, uint256 tokens)
        external
        stateOpen(questionId)
        previousBondMustNotBeatMaxPrevious(questionId, maxPrevious)
    {
        _submitAnswerERC20(questionId, answer, msg.sender, tokens);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function submitAnswerForERC20(
        bytes32 questionId,
        bytes32 answer,
        uint256 maxPrevious,
        address answerer,
        uint256 tokens
    ) external stateOpen(questionId) previousBondMustNotBeatMaxPrevious(questionId, maxPrevious) {
        if (answerer == NULL_ADDRESS) revert AnswererMustBeNonZero();
        _submitAnswerERC20(questionId, answer, answerer, tokens);
    }

    function _submitAnswerERC20(bytes32 questionId, bytes32 answer, address answerer, uint256 tokens) internal {
        (uint256 bond, uint256 fee, uint256 timeoutPct) = _applyBondTiers(questionId, tokens);
        _requireBondValid(questionId, bond);
        _validateAnswer(questionId, answer);
        _addAnswerToHistory(questionId, answer, answerer, bond);
        _updateCurrentAnswer(questionId, answer, _effectiveTimeout(questionId, timeoutPct));
        // Credit the fee (an effect) before pulling tokens (the external call), per CEI.
        if (fee > 0) {
            // fee goes to the arbitrator, or the treasury if there is no arbitrator
            address arbitrator = _arbitratorOf(questionId);
            address recipient = arbitrator == NULL_ADDRESS ? treasury : arbitrator;
            balanceOf[recipient] = balanceOf[recipient] + fee;
            emit LogBondTierFeePaid(questionId, recipient, fee);
        }
        _deductTokensOrRevert(tokens);
    }

    // The user sends us bond+fee as a single payment.
    // We need to work out how much of it is supposed to be the bond and how much the fee.
    // Find the appropriate bond tier, split them out, and also return the timeout multiplier.
    // If they exceeded one tier but didn't cover bond+fee in the next tier up,
    // ...we'll assume they sent the max bond from the lower tier with a needlessly high fee.
    function _applyBondTiers(bytes32 questionId, uint256 value)
        internal
        view
        returns (uint256 bond, uint256 fee, uint256 timeoutPct)
    {
        BondTier[] storage tiers = templateBondTiers[_questions[questionId].templateId];
        if (tiers.length == 0) {
            return (value, 0, 100);
        }
        uint256 minBond = _minBondOf(questionId); // > 0 guaranteed for bond tiers at ask time
        uint256 feePct = 0;
        timeoutPct = 100; // implicit first tier [100, 100, 0]
        uint256 n = tiers.length;
        for (uint256 i = 0; i < n; i++) {
            // threshold scaled by 100 so it compares against value * 10000 without dividing first
            uint256 threshold = minBond * tiers[i].bondThresholdPct;
            // Below this threshold at the current (lower) fee? Then the bond belongs in the current tier.
            if (value * 10000 < threshold * (100 + feePct)) break;
            // Reached it, but not enough value to also cover this tier's fee? Keep the bond in the lower
            // tier -- its highest allowed value, just under the threshold -- at the lower tier's timeout,
            // and treat the excess as a fee. The higher tier (and its longer timeout) is entered only once
            // its fee is covered.
            if (value * 10000 < threshold * (100 + tiers[i].feePct)) {
                bond = (threshold - 1) / 100;
                fee = value - bond;
                return (bond, fee, timeoutPct);
            }
            // Past the plateau: this tier's fee is fully covered, so adopt it then try the next tier up.
            feePct = tiers[i].feePct;
            timeoutPct = tiers[i].timeoutPct;
        }
        bond = value * 100 / (100 + feePct);
        fee = value - bond;
        return (bond, fee, timeoutPct);
    }

    // The base timeout scaled by the bond tier's percentage, up to a maximum of 365 days
    function _effectiveTimeout(bytes32 questionId, uint256 timeoutPct) internal view returns (uint32) {
        uint256 eff = uint256(_questions[questionId].timeout) * timeoutPct / 100;
        if (eff > 365 days) eff = 365 days;
        // forge-lint: disable-next-line(unsafe-typecast) -- clamped to 365 days, well within uint32
        return uint32(eff);
    }

    // Ensures bond is at least minBond, and double the previous bond
    function _requireBondValid(bytes32 questionId, uint256 bond) internal view {
        if (bond == 0) revert BondMustBePositive();
        uint256 currentBond = _questions[questionId].bond;
        if (currentBond == 0) {
            if (bond < _minBondOf(questionId)) revert BondMustExceedTheMinimum();
        } else {
            if (bond < (currentBond * 2)) revert BondMustBeDoubleAtLeastPreviousBond();
        }
    }

    function _addAnswerToHistory(bytes32 questionId, bytes32 answer, address answerer, uint256 bond) internal {
        bytes32 newHistoryHash =
            keccak256(abi.encodePacked(_questions[questionId].historyHash, answer, bond, answerer, false));

        // Update the current bond tier, if there's a bond (ie anything except arbitration)
        if (bond > 0) {
            _questions[questionId].bond = bond;
        }
        _questions[questionId].historyHash = newHistoryHash;

        emit LogNewAnswer(answer, questionId, newHistoryHash, answerer, bond, block.timestamp, false);
    }

    function _updateCurrentAnswer(bytes32 questionId, bytes32 answer, uint32 effectiveTimeout) internal {
        _questions[questionId].bestAnswer = answer;
        // forge-lint: disable-next-line(unsafe-typecast) -- safe until 2106; effectiveTimeout clamped to 1 year
        _questions[questionId].finalizeTs = uint32(block.timestamp) + effectiveTimeout;
    }

    // Like _updateCurrentAnswer but without advancing the timeout
    function _updateCurrentAnswerByArbitrator(bytes32 questionId, bytes32 answer) internal {
        _questions[questionId].bestAnswer = answer;
        // forge-lint: disable-next-line(unsafe-typecast) -- safe until 2106
        _questions[questionId].finalizeTs = uint32(block.timestamp);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function notifyOfArbitrationRequest(bytes32 questionId, address requester, uint256 maxPrevious)
        external
        onlyArbitrator(questionId)
        stateOpen(questionId)
        previousBondMustNotBeatMaxPrevious(questionId, maxPrevious)
    {
        if (_questions[questionId].finalizeTs <= UNANSWERED) {
            revert QuestionMustAlreadyHaveAnAnswerWhenArbitrationIsRequested();
        }
        _questions[questionId].isPendingArbitration = true;
        emit LogNotifyOfArbitrationRequest(questionId, requester);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function cancelArbitration(bytes32 questionId)
        external
        onlyArbitrator(questionId)
        statePendingArbitration(questionId)
    {
        _questions[questionId].isPendingArbitration = false;
        // Re-extend by the current bond's tier-scaled timeout, not the base timeout, so the fresh window
        // matches what a normal answer at this bond would get.
        (, uint256 timeoutPct) = _tierPctsForBond(questionId, _questions[questionId].bond);
        // forge-lint: disable-next-line(unsafe-typecast) -- safe until 2106; effective timeout capped at 1 year
        _questions[questionId].finalizeTs = uint32(block.timestamp) + _effectiveTimeout(questionId, timeoutPct);
        emit LogCancelArbitration(questionId);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function submitAnswerByArbitrator(bytes32 questionId, bytes32 answer, address answerer)
        public
        onlyArbitrator(questionId)
        statePendingArbitration(questionId)
    {
        if (answerer == NULL_ADDRESS) revert AnswererMustBeProvided();
        _validateAnswer(questionId, answer);
        emit LogFinalize(questionId, answer);

        _questions[questionId].isPendingArbitration = false;
        _addAnswerToHistory(questionId, answer, answerer, 0);
        _updateCurrentAnswerByArbitrator(questionId, answer);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function assignWinnerAndSubmitAnswerByArbitrator(
        bytes32 questionId,
        bytes32 answer,
        address payeeIfWrong,
        bytes32 lastHistoryHash,
        bytes32 lastAnswer,
        address lastAnswerer
    ) external {
        _verifyHistoryInputOrRevert(
            _questions[questionId].historyHash, lastHistoryHash, lastAnswer, _questions[questionId].bond, lastAnswerer
        );

        address payee = (_questions[questionId].bestAnswer == answer) ? lastAnswerer : payeeIfWrong;
        submitAnswerByArbitrator(questionId, answer, payee);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function isFinalized(bytes32 questionId) public view returns (bool) {
        uint32 finalizeTs = _questions[questionId].finalizeTs;
        // forge-lint: disable-next-line(unsafe-typecast) -- block.timestamp fits uint32 until 2106
        uint32 nowTs = uint32(block.timestamp);
        return !_questions[questionId].isPendingArbitration && finalizeTs > UNANSWERED && finalizeTs <= nowTs;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getFinalAnswer(bytes32 questionId) external view stateFinalized(questionId) returns (bytes32) {
        return _questions[questionId].bestAnswer;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function resultFor(bytes32 questionId) public view stateFinalized(questionId) returns (bytes32) {
        return _questions[questionId].bestAnswer;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function isSettledTooSoon(bytes32 questionId) public view returns (bool) {
        return (resultFor(questionId) == UNRESOLVED_ANSWER);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function resultForOnceSettled(bytes32 questionId) external view returns (bytes32) {
        bytes32 result = resultFor(questionId);
        if (result == UNRESOLVED_ANSWER) {
            // Try the replacement
            bytes32 replacementId = reopenedQuestions[questionId];
            if (replacementId == bytes32(0x0)) revert QuestionWasSettledTooSoonAndHasNotBeenReopened();
            // We only try one layer down rather than recursing to keep the gas costs predictable
            result = resultFor(replacementId);
            if (result == UNRESOLVED_ANSWER) revert QuestionReplacementWasSettledTooSoonAndHasNotBeenReopened();
        }
        return result;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function reopenQuestionERC20(AskQuestionArgs calldata args, bytes32 reopensQuestionId, uint256 tokens)
        public
        returns (
            // stateNotCreated is enforced by the internal _askQuestion
            bytes32
        )
    {
        if (!isSettledTooSoon(reopensQuestionId)) revert YouCanOnlyReopenQuestionsThatResolvedAsSettledTooSoon();

        bytes32 contentHash = _contentHash(
            args.templateId, args.openingTs, args.params, args.outcomes, args.description, args.category, args.lang
        );

        // A reopening must exactly match the original question, except for the nonce and the creator.
        // The raw comparisons are correct because the contentHash match pins the same templateId, hence the
        // same template defaults, so stored-vs-supplied raw values agree iff the effective values agree.
        if (contentHash != _questions[reopensQuestionId].contentHash) revert ContentHashMismatch();
        if (args.arbitrator != _questions[reopensQuestionId].arbitrator) revert ArbitratorMismatch();
        if (args.timeout != _questions[reopensQuestionId].timeout) revert TimeoutMismatch();
        if (args.openingTs != _questions[reopensQuestionId].openingTs) revert OpeningTsMismatch();
        if (args.minBond != _questions[reopensQuestionId].minBond) revert MinBondMismatch();

        // If the the question was itself reopening some previous question, you'll have to re-reopen the previous question first.
        // This ensures the bounty can be passed on to the next attempt of the original question.
        if (reopenerQuestions[reopensQuestionId]) revert QuestionIsAlreadyReopeningAPreviousQuestion();

        bytes32 questionId = _createQuestion(args, tokens);
        _recordReopening(questionId, reopensQuestionId);
        _deductTokensOrRevert(tokens);
        return questionId;
    }

    // Link a reopening to the question it replaces and move the bounty across (handling the case where the
    // prior reopening was itself settled too soon).
    function _recordReopening(bytes32 questionId, bytes32 reopensQuestionId) internal {
        // Normally the bounty comes from the question being reopened.
        bytes32 takeBountyFromQuestionId = reopensQuestionId;
        // A question can only be reopened once, unless that reopening was again settled too soon: in that
        // case overwrite it and take its bounty, detaching the failed reopener so it can be reopened again
        // (without bounty).
        bytes32 existingReopenQuestionId = reopenedQuestions[reopensQuestionId];
        if (existingReopenQuestionId != bytes32(0)) {
            if (!isSettledTooSoon(existingReopenQuestionId)) revert QuestionHasAlreadyBeenReopened();
            reopenerQuestions[existingReopenQuestionId] = false;
            takeBountyFromQuestionId = existingReopenQuestionId;
        }
        reopenedQuestions[reopensQuestionId] = questionId;
        reopenerQuestions[questionId] = true;
        uint256 movedBounty = _questions[takeBountyFromQuestionId].bounty;
        _questions[questionId].bounty = movedBounty + _questions[questionId].bounty;
        _questions[takeBountyFromQuestionId].bounty = 0;
        // The carried-over bounty lands on the new question; log it so the per-question bounty is
        // reconstructable from events (the old question's is consumed, signalled by LogReopenQuestion).
        if (movedBounty > 0) {
            emit LogFundAnswerBounty(questionId, movedBounty, _questions[questionId].bounty, msg.sender);
        }
        emit LogReopenQuestion(questionId, reopensQuestionId);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getFinalAnswerIfMatches(
        bytes32 questionId,
        bytes32 contentHash,
        address arbitrator,
        uint32 minTimeout,
        uint256 minBond
    ) external view stateFinalized(questionId) returns (bytes32) {
        if (contentHash != _questions[questionId].contentHash) revert ContentHashMismatch();
        if (arbitrator != _arbitratorOf(questionId)) revert ArbitratorMismatch();
        if (minTimeout > _questions[questionId].timeout) revert TimeoutMustBeLongEnough();
        if (minBond > _questions[questionId].bond) revert BondMustBeHighEnough();
        return _questions[questionId].bestAnswer;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function claimWinnings(
        bytes32 questionId,
        bytes32[] memory historyHashes,
        address[] memory addrs,
        uint256[] memory bonds,
        bytes32[] memory answers
    ) public stateFinalized(questionId) {
        if (historyHashes.length == 0) revert AtLeastOneHistoryHashEntryMustBeProvided();

        // These are only set if we split our claim over multiple transactions.
        address payee = questionClaims[questionId].payee;
        uint256 lastBond = questionClaims[questionId].lastBond;
        uint256 queuedFunds = 0;

        // Starts as the hash of the final answer submitted. It'll be cleared when we're done.
        // If we're splitting the claim over multiple transactions, it'll be the hash where we left off last time
        bytes32 lastHistoryHash = _questions[questionId].historyHash;

        bytes32 bestAnswer = _questions[questionId].bestAnswer;

        uint256 i;
        for (i = 0; i < historyHashes.length; i++) {
            _verifyHistoryInputOrRevert(lastHistoryHash, historyHashes[i], answers[i], bonds[i], addrs[i]);

            queuedFunds = queuedFunds + lastBond;
            (queuedFunds, payee) =
                _processHistoryItem(questionId, bestAnswer, queuedFunds, payee, addrs[i], bonds[i], answers[i]);

            // Line the bond up for next time, when it will be added to somebody's queuedFunds
            lastBond = bonds[i];

            // Take a fraction of all bonds except the final one and credit it to the treasury (a 0x0
            // treasury leaves it in the contract, ie burned, as before). This creates a cost to
            // increasing your own bond, which could be used to delay resolution maliciously.
            if (lastBond != _questions[questionId].bond) {
                uint256 claimFee = lastBond / BOND_CLAIM_FEE_PROPORTION;
                lastBond = lastBond - claimFee;
                balanceOf[treasury] = balanceOf[treasury] + claimFee;
            }

            lastHistoryHash = historyHashes[i];
        }

        if (lastHistoryHash != NULL_HASH) {
            // We haven't yet got to the null hash (1st answer), ie the caller didn't supply the full answer chain.
            // Persist the details so we can pick up later where we left off later.

            // Pay out the latest payee, only keeping back lastBond which the next may have a claim on
            _payPayee(questionId, payee, queuedFunds);

            questionClaims[questionId].payee = payee;
            questionClaims[questionId].lastBond = lastBond;
        } else {
            // There is nothing left below us so the payee can keep what remains
            _payPayee(questionId, payee, queuedFunds + lastBond);
            delete questionClaims[questionId];
        }

        // forge-lint: disable-next-line(missing-events-access-control) -- question history hash rewound during claim; derivable from LogNewAnswer + LogClaim
        _questions[questionId].historyHash = lastHistoryHash;
    }

    function _payPayee(bytes32 questionId, address payee, uint256 value) internal {
        // forge-lint: disable-next-line(missing-events-access-control) -- balance credit emitted by the following LogClaim
        balanceOf[payee] = balanceOf[payee] + value;
        emit LogClaim(questionId, payee, value);
    }

    function _verifyHistoryInputOrRevert(
        bytes32 lastHistoryHash,
        bytes32 historyHash,
        bytes32 answer,
        uint256 bond,
        address addr
    ) internal pure {
        if (lastHistoryHash != keccak256(abi.encodePacked(historyHash, answer, bond, addr, false))) {
            revert HistoryInputProvidedDidNotMatchTheExpectedHash();
        }
    }

    function _processHistoryItem(
        bytes32 questionId,
        bytes32 bestAnswer,
        uint256 queuedFunds,
        address payee,
        address addr,
        uint256 bond,
        bytes32 answer
    ) internal returns (uint256, address) {
        if (answer == bestAnswer) {
            if (payee == NULL_ADDRESS) {
                // The entry is for the first payee we come to, ie the winner.
                // They get the question bounty.
                payee = addr;

                if (bestAnswer != UNRESOLVED_ANSWER && _questions[questionId].bounty > 0) {
                    _payPayee(questionId, payee, _questions[questionId].bounty);
                    _questions[questionId].bounty = 0;
                }
            } else if (addr != payee) {
                // Answerer has changed, ie we found someone lower down who needs to be paid

                // The lower answerer will take over receiving bonds from higher answerer.
                // They should also be paid the takeover fee, which is set at a rate equivalent to their bond.
                // (This is our arbitrary rule, to give consistent right-answerers a defence against high-rollers.)

                // There should be enough for the fee, but if not, take what we have.
                // There's an edge case involving weird arbitrator behaviour where we may be short.
                uint256 answerTakeoverFee = (queuedFunds >= bond) ? bond : queuedFunds;
                // Settle up with the old (higher-bonded) payee
                _payPayee(questionId, payee, queuedFunds - answerTakeoverFee);

                // Now start queuedFunds again for the new (lower-bonded) payee
                payee = addr;
                queuedFunds = answerTakeoverFee;
            }
        }

        return (queuedFunds, payee);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function claimMultipleAndWithdrawBalance(
        bytes32[] memory questionIds,
        uint256[] memory lengths,
        bytes32[] memory histHashes,
        address[] memory addrs,
        uint256[] memory bonds,
        bytes32[] memory answers
    )
        public
        stateAny // The finalization checks are done in the claimWinnings function

    {
        uint256 i = 0;
        for (uint256 qi = 0; qi < questionIds.length; qi++) {
            bytes32 qid = questionIds[qi];
            uint256 ln = lengths[qi];
            bytes32[] memory hh = new bytes32[](ln);
            address[] memory ad = new address[](ln);
            uint256[] memory bo = new uint256[](ln);
            bytes32[] memory an = new bytes32[](ln);
            for (uint256 j = 0; j < ln; j++) {
                hh[j] = histHashes[i];
                ad[j] = addrs[i];
                bo[j] = bonds[i];
                an[j] = answers[i];
                i++;
            }
            claimWinnings(qid, hh, ad, bo, an);
        }
        withdraw();
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getContentHash(bytes32 questionId) public view questionMustExist(questionId) returns (bytes32) {
        return _questions[questionId].contentHash;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getArbitrator(bytes32 questionId) public view questionMustExist(questionId) returns (address) {
        return _arbitratorOf(questionId);
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getOpeningTS(bytes32 questionId) public view questionMustExist(questionId) returns (uint32) {
        return _questions[questionId].openingTs;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getTimeout(bytes32 questionId) public view questionMustExist(questionId) returns (uint32) {
        return _questions[questionId].timeout;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getFinalizeTS(bytes32 questionId) public view questionMustExist(questionId) returns (uint32) {
        return _questions[questionId].finalizeTs;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function isPendingArbitration(bytes32 questionId) public view questionMustExist(questionId) returns (bool) {
        return _questions[questionId].isPendingArbitration;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getBounty(bytes32 questionId) public view questionMustExist(questionId) returns (uint256) {
        return _questions[questionId].bounty;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getBestAnswer(bytes32 questionId) public view questionMustExist(questionId) returns (bytes32) {
        return _questions[questionId].bestAnswer;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getHistoryHash(bytes32 questionId) public view questionMustExist(questionId) returns (bytes32) {
        return _questions[questionId].historyHash;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getBond(bytes32 questionId) public view questionMustExist(questionId) returns (uint256) {
        return _questions[questionId].bond;
    }

    /// @inheritdoc IRealityETHCore_ERC20
    function getMinBond(bytes32 questionId) public view questionMustExist(questionId) returns (uint256) {
        return _minBondOf(questionId);
    }
}
