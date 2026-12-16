// SPDX-License-Identifier: MIT
pragma solidity 0.8.22;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/**
 * @title TokenVestingVault
 * @notice Production-grade ERC-20 cliff + linear token vesting vault for Web3 teams, advisors, and token launches.
 * @dev Supports multiple schedules per beneficiary, batch funding, optional revocability with strict vested-amount
 *      protection, USDT void-return compatibility, fee-on-transfer guard, and strict solvency isolation.
 */
contract TokenVestingVault {
    struct Schedule {
        address beneficiary;
        uint64 start;
        uint64 cliff;
        uint64 duration;
        bool revocable;
        bool revoked;
        uint256 totalAmount;
        uint256 released;
    }

    event ScheduleCreated(
        uint256 indexed scheduleId,
        address indexed beneficiary,
        uint256 amount,
        uint64 start,
        uint64 cliff,
        uint64 duration,
        bool revocable
    );
    event TokensReleased(uint256 indexed scheduleId, address indexed beneficiary, uint256 amount);
    event ScheduleRevoked(uint256 indexed scheduleId, address indexed beneficiary, uint256 unvestedRefunded);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event Recovered(address indexed token, address indexed to, uint256 amount);

    error Unauthorized();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidSchedule();
    error NothingToRelease();
    error NotRevocable();
    error AlreadyRevoked();
    error Reentrancy();
    error TransferFailed();
    error FeeOnTransferNotSupported();
    error CannotRecoverProtectedToken();
    error ArrayLengthMismatch();

    uint256 private constant NOT_ENTERED = 1;
    uint256 private constant ENTERED = 2;

    IERC20 public immutable token;
    address public owner;
    address public pendingOwner;
    uint256 public totalLockedObligations;
    uint256 public nextScheduleId;

    uint256 private _reentrancyStatus = NOT_ENTERED;

    mapping(uint256 => Schedule) public schedules;
    mapping(address => uint256[]) private _beneficiarySchedules;

    modifier nonReentrant() {
        if (_reentrancyStatus == ENTERED) revert Reentrancy();
        _reentrancyStatus = ENTERED;
        _;
        _reentrancyStatus = NOT_ENTERED;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(address _token) {
        if (_token == address(0)) revert ZeroAddress();
        token = IERC20(_token);
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                             VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function getBeneficiaryScheduleIds(address beneficiary) external view returns (uint256[] memory) {
        return _beneficiarySchedules[beneficiary];
    }

    function vestedAmount(uint256 scheduleId, uint64 timestamp) public view returns (uint256) {
        Schedule memory s = schedules[scheduleId];
        if (s.beneficiary == address(0)) return 0;
        if (s.revoked) return s.totalAmount; // totalAmount truncated to vested-at-revoke upon revocation
        if (timestamp < s.cliff) return 0;
        if (timestamp >= s.start + s.duration) return s.totalAmount;
        return (s.totalAmount * (uint256(timestamp) - uint256(s.start))) / uint256(s.duration);
    }

    function releasableAmount(uint256 scheduleId) public view returns (uint256) {
        Schedule memory s = schedules[scheduleId];
        uint256 vested = vestedAmount(scheduleId, uint64(block.timestamp));
        return vested > s.released ? vested - s.released : 0;
    }

    /*//////////////////////////////////////////////////////////////
                           USER CLAIM ACTIONS
    //////////////////////////////////////////////////////////////*/

    function release(uint256 scheduleId) public nonReentrant returns (uint256 amount) {
        Schedule storage s = schedules[scheduleId];
        if (s.beneficiary == address(0)) revert InvalidSchedule();
        if (msg.sender != s.beneficiary && msg.sender != owner) revert Unauthorized();

        amount = releasableAmount(scheduleId);
        if (amount == 0) revert NothingToRelease();

        s.released += amount;
        totalLockedObligations -= amount;

        _safeTransfer(token, s.beneficiary, amount);
        emit TokensReleased(scheduleId, s.beneficiary, amount);
    }

    function releaseAllFor(address beneficiary) external returns (uint256 totalReleased) {
        if (msg.sender != beneficiary && msg.sender != owner) revert Unauthorized();
        uint256[] memory ids = _beneficiarySchedules[beneficiary];
        for (uint256 i = 0; i < ids.length; i++) {
            if (releasableAmount(ids[i]) > 0) {
                totalReleased += release(ids[i]);
            }
        }
        if (totalReleased == 0) revert NothingToRelease();
    }

    /*//////////////////////////////////////////////////////////////
                            ADMIN FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function createSchedule(
        address beneficiary,
        uint256 amount,
        uint64 start,
        uint64 cliffDuration,
        uint64 duration,
        bool revocable
    ) external nonReentrant onlyOwner returns (uint256 scheduleId) {
        scheduleId = _createSingle(beneficiary, amount, start, cliffDuration, duration, revocable);
        _pullExactTokens(msg.sender, amount);
    }

    function createBatchSchedules(
        address[] calldata beneficiaries,
        uint256[] calldata amounts,
        uint64 start,
        uint64 cliffDuration,
        uint64 duration,
        bool revocable
    ) external nonReentrant onlyOwner returns (uint256[] memory scheduleIds) {
        uint256 len = beneficiaries.length;
        if (len == 0 || len != amounts.length) revert ArrayLengthMismatch();

        scheduleIds = new uint256[](len);
        uint256 totalPull = 0;
        for (uint256 i = 0; i < len; i++) {
            scheduleIds[i] = _createSingle(beneficiaries[i], amounts[i], start, cliffDuration, duration, revocable);
            totalPull += amounts[i];
        }
        _pullExactTokens(msg.sender, totalPull);
    }

    /// @notice Revokes an unvested portion of a revocable schedule; already-vested tokens stay 100% claimable by beneficiary.
    function revoke(uint256 scheduleId) external nonReentrant onlyOwner returns (uint256 unvested) {
        Schedule storage s = schedules[scheduleId];
        if (s.beneficiary == address(0)) revert InvalidSchedule();
        if (!s.revocable) revert NotRevocable();
        if (s.revoked) revert AlreadyRevoked();

        uint256 vested = vestedAmount(scheduleId, uint64(block.timestamp));
        unvested = s.totalAmount - vested;

        s.revoked = true;
        s.totalAmount = vested; // Preserve every wei already vested for beneficiary to release later
        totalLockedObligations -= unvested;

        if (unvested > 0) {
            _safeTransfer(token, owner, unvested);
        }
        emit ScheduleRevoked(scheduleId, s.beneficiary, unvested);
    }

    function recoverERC20(address tokenAddress, address to, uint256 amount) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        if (tokenAddress == address(token)) {
            uint256 bal = token.balanceOf(address(this));
            if (bal <= totalLockedObligations || amount > bal - totalLockedObligations) {
                revert CannotRecoverProtectedToken();
            }
        }
        _safeTransfer(IERC20(tokenAddress), to, amount);
        emit Recovered(tokenAddress, to, amount);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        address prev = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(prev, owner);
    }

    /*//////////////////////////////////////////////////////////////
                           INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    function _createSingle(
        address beneficiary,
        uint256 amount,
        uint64 start,
        uint64 cliffDuration,
        uint64 duration,
        bool revocable
    ) private returns (uint256 scheduleId) {
        if (beneficiary == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (duration == 0 || cliffDuration > duration) revert InvalidSchedule();

        uint64 cliff = start + cliffDuration;
        scheduleId = nextScheduleId++;
        schedules[scheduleId] = Schedule({
            beneficiary: beneficiary,
            start: start,
            cliff: cliff,
            duration: duration,
            revocable: revocable,
            revoked: false,
            totalAmount: amount,
            released: 0
        });
        _beneficiarySchedules[beneficiary].push(scheduleId);
        totalLockedObligations += amount;

        emit ScheduleCreated(scheduleId, beneficiary, amount, start, cliff, duration, revocable);
    }

    function _pullExactTokens(address from, uint256 amount) private {
        uint256 balBefore = token.balanceOf(address(this));
        _safeTransferFrom(token, from, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - balBefore;
        if (received != amount) revert FeeOnTransferNotSupported();
    }

    function _safeTransfer(IERC20 tok, address to, uint256 value) private {
        (bool ok, bytes memory data) = address(tok).call(abi.encodeWithSelector(IERC20.transfer.selector, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(IERC20 tok, address from, address to, uint256 value) private {
        (bool ok, bytes memory data) = address(tok).call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}