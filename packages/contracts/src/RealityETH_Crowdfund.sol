// SPDX-License-Identifier: GPL-3.0-only

pragma solidity ^0.8.20;

/// @dev The calls the crowdfund makes, common to every RealityETH version from 2.0, ETH and ERC20.
interface IRealityETHAnswerable {
    function token() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    function getBestAnswer(bytes32 questionId) external view returns (bytes32);
    function submitAnswer(bytes32 questionId, bytes32 answer, uint256 maxPrevious) external payable;
    function submitAnswerERC20(bytes32 questionId, bytes32 answer, uint256 maxPrevious, uint256 tokens) external;
    function withdraw() external;
}

/// @title Posts one crowdfund's answer and holds its reality.eth position
/// @notice Only the RealityETH_Crowdfund contract that created it can use it.
contract CrowdfundHolder {
    error OnlyCrowdfund();
    error TransferFailed();

    address private immutable crowdfund;

    constructor() {
        crowdfund = msg.sender;
    }

    modifier onlyCrowdfund() {
        if (msg.sender != crowdfund) revert OnlyCrowdfund();
        _;
    }

    receive() external payable {}

    function submit(IRealityETHAnswerable realityETH, address token, bytes32 questionId, bytes32 answer, uint256 maxPrevious, uint256 bond) external payable onlyCrowdfund {
        if (token == address(0)) {
            realityETH.submitAnswer{value: bond}(questionId, answer, maxPrevious);
        } else {
            _call(token, abi.encodeWithSelector(0x095ea7b3, address(realityETH), bond));
            realityETH.submitAnswerERC20(questionId, answer, maxPrevious, bond);
        }
    }

    function collect(IRealityETHAnswerable realityETH, address token) external onlyCrowdfund returns (uint256 amount) {
        if (realityETH.balanceOf(address(this)) > 0) realityETH.withdraw();
        if (token == address(0)) {
            amount = address(this).balance;
            if (amount > 0) {
                (bool ok, ) = crowdfund.call{value: amount}("");
                if (!ok) revert TransferFailed();
            }
        } else {
            amount = IRealityETHAnswerable(token).balanceOf(address(this));
            if (amount > 0) _call(token, abi.encodeWithSelector(0xa9059cbb, crowdfund, amount));
        }
    }

    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length == 0 ? token.code.length == 0 : !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}

/// @title Crowdfunded bonds for reality.eth answers
/// @notice Anyone can open a crowdfund for one answer to one question with one exact bond, on any RealityETH
/// contract: in ETH on a native one, or in the token of an ERC20 one. Contributors deposit until it holds exactly
/// the bond, and the deposit that fills it posts the answer; if reality.eth would refuse the answer, that deposit
/// reverts. Whatever reality.eth pays back is shared in proportion to deposits. Deposits can be withdrawn at any time
/// before the answer is posted. There is no owner, no fee and no upgrade.
/// @dev Reality.eth pays the address that posted an answer, and anyone can call claimWinnings. So each posted
/// crowdfund answers through its own holder, a minimal proxy created when it posts, and everything reality.eth pays
/// that holder belongs to that crowdfund alone.
// solhint-disable-next-line contract-name-camelcase
contract RealityETH_Crowdfund {
    /// @notice A crowdfund with these terms already exists
    error CrowdfundExists();
    /// @notice No crowdfund has this id
    error NoCrowdfund();
    /// @notice The bond must be positive
    error BondIsZero();
    /// @notice The RealityETH address has no code
    error NoRealityETH();
    /// @notice The crowdfund's answer has been posted, so deposits are locked
    error AlreadyPosted();
    /// @notice The crowdfund's answer has not been posted
    error NotPosted();
    /// @notice The deposit is zero
    error NothingToDeposit();
    /// @notice A token crowdfund takes no ETH
    error TokenCrowdfundTakesNoETH();
    /// @notice The token delivered less than the amount transferred
    error TokenTookAFee();
    /// @notice The caller has no deposit in this crowdfund
    error NoDeposit();
    /// @notice The crowdfund's answer is already the current answer
    error AnswerAlreadyStands();
    /// @notice A token or ETH transfer failed
    error TransferFailed();
    /// @notice The holder could not be created
    error HolderCreationFailed();
    /// @notice Reentrant call
    error Reentrancy();

    /// @dev `token` is the zero address for a crowdfund in ETH.
    struct Crowdfund {
        IRealityETHAnswerable realityETH;
        bool posted;
        address token;
        bytes32 questionId;
        bytes32 answer;
        uint256 bond;
        uint256 maxPrevious;
        uint256 totalDeposited;
        uint256 collected;
    }

    /// @notice The code every holder runs.
    address public immutable holderImplementation;
    bytes32 private immutable holderCodeHash;

    mapping(bytes32 crowdfundId => Crowdfund crowdfund) public crowdfunds;
    mapping(bytes32 crowdfundId => mapping(address contributor => uint256 amount)) public deposits;
    mapping(bytes32 crowdfundId => mapping(address contributor => uint256 amount)) public claimed;

    uint256 private lock = 1;

    event CrowdfundCreated(bytes32 indexed crowdfundId, address indexed realityETH, bytes32 indexed questionId, bytes32 answer, uint256 bond, uint256 maxPrevious, address token);
    event Deposited(bytes32 indexed crowdfundId, address indexed contributor, uint256 amount);
    event Withdrawn(bytes32 indexed crowdfundId, address indexed contributor, uint256 amount);
    event AnswerPosted(bytes32 indexed crowdfundId, address holder);
    event Collected(bytes32 indexed crowdfundId, uint256 amount);
    event Claimed(bytes32 indexed crowdfundId, address indexed contributor, uint256 amount);

    modifier nonReentrant() {
        if (lock != 1) revert Reentrancy();
        lock = 2;
        _;
        lock = 1;
    }

    constructor() {
        address implementation = address(new CrowdfundHolder());
        holderImplementation = implementation;
        holderCodeHash = keccak256(_proxyCode(implementation));
    }

    receive() external payable {}

    /// @notice The id of the crowdfund with these terms, whether or not it exists yet.
    function crowdfundId(IRealityETHAnswerable realityETH, bytes32 questionId, bytes32 answer, uint256 bond, uint256 maxPrevious) public pure returns (bytes32) {
        return keccak256(abi.encode(realityETH, questionId, answer, bond, maxPrevious));
    }

    /// @notice Terms and totals of crowdfund `id`; all zero if it does not exist.
    function getCrowdfund(bytes32 id) external view returns (Crowdfund memory) {
        return crowdfunds[id];
    }

    /// @notice The address that posts crowdfund `id`'s answer on reality.eth and receives its payouts.
    function holderOf(bytes32 id) public view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), id, holderCodeHash)))));
    }

    /// @notice Open a crowdfund. Anyone can; each set of terms has one crowdfund.
    /// @param realityETH The RealityETH contract. Its `token()` is the crowdfund's token; without one, it is in ETH.
    /// @param questionId The question to answer.
    /// @param answer The answer to post.
    /// @param bond The exact bond to collect and post, in wei or token units.
    /// @param maxPrevious The highest current bond to post over; zero disables the check.
    function createCrowdfund(IRealityETHAnswerable realityETH, bytes32 questionId, bytes32 answer, uint256 bond, uint256 maxPrevious) external returns (bytes32 id) {
        if (bond == 0) revert BondIsZero();
        if (address(realityETH).code.length == 0) revert NoRealityETH();
        id = crowdfundId(realityETH, questionId, answer, bond, maxPrevious);
        if (crowdfunds[id].bond != 0) revert CrowdfundExists();
        address token;
        try realityETH.token() returns (address t) {
            token = t;
        } catch {}
        crowdfunds[id] = Crowdfund(realityETH, false, token, questionId, answer, bond, maxPrevious, 0, 0);
        emit CrowdfundCreated(id, address(realityETH), questionId, answer, bond, maxPrevious, token);
    }

    /// @notice Deposit into crowdfund `id`. In a token crowdfund, approve this contract first, pass `amount` and send
    /// no ETH. In an ETH crowdfund, send the ETH with the call; `amount` is ignored. Only what the crowdfund still
    /// needs is taken, and excess ETH is sent back. The deposit that fills the crowdfund posts its answer and locks
    /// the deposits; it reverts if the answer is already the current answer or reality.eth refuses it.
    function deposit(bytes32 id, uint256 amount) external payable nonReentrant {
        Crowdfund storage c = crowdfunds[id];
        if (c.bond == 0) revert NoCrowdfund();
        if (c.posted) revert AlreadyPosted();
        bool native = c.token == address(0);
        if (native) amount = msg.value;
        else if (msg.value != 0) revert TokenCrowdfundTakesNoETH();
        uint256 room = c.bond - c.totalDeposited;
        uint256 taken = amount > room ? room : amount;
        if (taken == 0) revert NothingToDeposit();
        deposits[id][msg.sender] += taken;
        c.totalDeposited += taken;
        if (native) {
            if (amount > taken) _sendETH(msg.sender, amount - taken);
        } else {
            uint256 before = _balanceOf(c.token, address(this));
            _call(c.token, abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), taken));
            if (_balanceOf(c.token, address(this)) - before != taken) revert TokenTookAFee();
        }
        emit Deposited(id, msg.sender, taken);
        if (c.totalDeposited == c.bond) _post(id, c);
    }

    /// @notice Take back your whole deposit from crowdfund `id`. Works at any time until the answer is posted.
    function withdraw(bytes32 id) external nonReentrant {
        Crowdfund storage c = crowdfunds[id];
        if (c.posted) revert AlreadyPosted();
        uint256 amount = deposits[id][msg.sender];
        if (amount == 0) revert NoDeposit();
        deposits[id][msg.sender] = 0;
        c.totalDeposited -= amount;
        _send(c.token, msg.sender, amount);
        emit Withdrawn(id, msg.sender, amount);
    }

    /// @notice Collect what reality.eth has credited to crowdfund `id` and send `contributor` their share. Anyone can
    /// call this for any contributor; the money only goes to the contributor. Reality.eth credits the crowdfund when
    /// someone calls claimWinnings there after the question is final. Call again whenever more arrives.
    function claim(bytes32 id, address contributor) external nonReentrant {
        Crowdfund storage c = crowdfunds[id];
        if (!c.posted) revert NotPosted();
        uint256 got = CrowdfundHolder(payable(holderOf(id))).collect(c.realityETH, c.token);
        if (got > 0) {
            c.collected += got;
            emit Collected(id, got);
        }
        uint256 amount = (c.collected * deposits[id][contributor]) / c.bond - claimed[id][contributor];
        if (amount == 0) return;
        claimed[id][contributor] += amount;
        _send(c.token, contributor, amount);
        emit Claimed(id, contributor, amount);
    }

    /// @notice What `claim` would send `contributor` from crowdfund `id` right now.
    function claimable(bytes32 id, address contributor) external view returns (uint256) {
        Crowdfund storage c = crowdfunds[id];
        if (!c.posted) return 0;
        address holder = holderOf(id);
        uint256 held = c.token == address(0) ? holder.balance : _balanceOf(c.token, holder);
        uint256 total = c.collected + held + c.realityETH.balanceOf(holder);
        return (total * deposits[id][contributor]) / c.bond - claimed[id][contributor];
    }

    function _post(bytes32 id, Crowdfund storage c) private {
        if (c.realityETH.getBestAnswer(c.questionId) == c.answer) revert AnswerAlreadyStands();
        c.posted = true;
        address holder = _createHolder(id);
        uint256 value;
        if (c.token == address(0)) value = c.bond;
        else _call(c.token, abi.encodeWithSelector(0xa9059cbb, holder, c.bond));
        CrowdfundHolder(payable(holder)).submit{value: value}(c.realityETH, c.token, c.questionId, c.answer, c.maxPrevious, c.bond);
        emit AnswerPosted(id, holder);
    }

    function _createHolder(bytes32 id) private returns (address holder) {
        bytes memory code = _proxyCode(holderImplementation);
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            holder := create2(0, add(code, 0x20), mload(code), id)
        }
        if (holder == address(0)) revert HolderCreationFailed();
    }

    function _proxyCode(address implementation) private pure returns (bytes memory) {
        return abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", implementation, hex"5af43d82803e903d91602b57fd5bf3");
    }

    function _send(address token, address to, uint256 amount) private {
        if (token == address(0)) _sendETH(to, amount);
        else _call(token, abi.encodeWithSelector(0xa9059cbb, to, amount));
    }

    function _sendETH(address to, uint256 amount) private {
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length == 0 ? token.code.length == 0 : !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _balanceOf(address token, address account) private view returns (uint256) {
        return IRealityETHAnswerable(token).balanceOf(account);
    }
}
