// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPostQuantumVerifier, ML_DSA_44_SIGNATURE_LENGTH} from "../PostQuantumAccount.sol";

interface IIglooStakingToken {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IIglooStakingDraw {
    function winner(address staking, uint256 epoch) external view returns (address);
}

contract IglooStaking {
    error InvalidDependency();
    error InvalidOpeningTime();
    error InvalidPosition();
    error InvalidLock();
    error StakingClosed();
    error StillLocked();
    error InvalidKey();
    error KeyRegistered();
    error InvalidSignature();
    error InvalidNonce();
    error IntentExpired();
    error TokenTransferFailed();
    error RewardTransferFailed();
    error InvalidFunding();
    error InvalidRewardRecipient();
    error EpochOpen();
    error NoRewards();
    error AlreadyClaimed();
    error Reentrancy();

    event KeyRegisteredFor(address indexed owner, address indexed keyBlob);
    event Staked(address indexed owner, uint256 indexed positionId, uint256 amount, uint8 lockDays, uint64 unlockAt);
    event StakeWithdrawn(address indexed owner, uint256 indexed positionId, uint256 indexed nonce, uint256 amount);
    event RewardsFunded(uint256 indexed epoch, uint256 amount);
    event RewardsRolled(uint256 indexed fromEpoch, uint256 indexed toEpoch, uint256 amount);
    event RegularClaimed(uint256 indexed epoch, address indexed owner, uint256 amount);
    event DrawClaimed(uint256 indexed epoch, address indexed winner, uint256 amount);
    event RewardRedirected(
        uint256 indexed epoch, address indexed owner, address indexed recipient, uint8 kind, uint256 nonce
    );

    bytes32 private constant REGISTER_DOMAIN = keccak256("IGLOO_STAKE_REGISTER_V1");
    bytes32 private constant WITHDRAW_DOMAIN = keccak256("IGLOO_STAKE_WITHDRAW_V1");
    bytes32 private constant REWARD_RECIPIENT_DOMAIN = keccak256("IGLOO_STAKE_REWARD_RECIPIENT_V1");
    uint8 private constant REGULAR_REWARD = 1;
    uint8 private constant DRAW_REWARD = 2;
    uint256 public constant SNAPSHOT_INTERVAL = 15 minutes;
    uint256 public constant EPOCH_LENGTH = 72 hours;
    uint256 public constant SNAPSHOTS_PER_EPOCH = EPOCH_LENGTH / SNAPSHOT_INTERVAL;

    IIglooStakingToken public immutable token;
    IPostQuantumVerifier public immutable verifier;
    IIglooStakingDraw public immutable draw;
    uint64 public immutable opensAt;

    struct StakePosition {
        uint128 amount;
        uint64 unlockAt;
        uint8 lockDays;
    }

    struct OwnerKey {
        address blob;
        bytes32 codeHash;
        uint256 nonce;
    }

    struct Checkpoint {
        uint64 slot;
        uint128 balance;
        uint256 lockBalance;
        uint256 cumulativeStake;
        uint256 cumulativeNonzero;
        uint256 cumulativeLock;
    }

    struct RegisteredOwner {
        address owner;
        uint64 firstSlot;
    }

    struct EpochFunding {
        uint112 funds;
        bool drawPaid;
        bool rolled;
    }

    uint128 public totalStaked;
    bool private entered;
    mapping(address => OwnerKey) public ownerKeys;
    mapping(address => StakePosition[]) public positions;
    mapping(address => bool) private isStakeOwner;
    mapping(address => Checkpoint[]) private ownerHistory;
    Checkpoint[] private totalHistory;
    RegisteredOwner[] private owners;
    mapping(uint256 => EpochFunding) private epochFunding;
    mapping(uint256 => mapping(address => bool)) public regularClaimed;

    modifier nonReentrant() {
        if (entered) revert Reentrancy();
        entered = true;
        _;
        entered = false;
    }

    constructor(address token_, address verifier_, address draw_, uint64 opensAt_) {
        if (token_.code.length == 0 || verifier_.code.length == 0 || draw_.code.length == 0) {
            revert InvalidDependency();
        }
        if (opensAt_ < block.timestamp) revert InvalidOpeningTime();
        token = IIglooStakingToken(token_);
        verifier = IPostQuantumVerifier(verifier_);
        draw = IIglooStakingDraw(draw_);
        opensAt = opensAt_;
    }

    function registrationMessage(address owner, address keyBlob, uint64 validUntil) public view returns (bytes memory) {
        return abi.encode(REGISTER_DOMAIN, block.chainid, address(this), owner, keyBlob, keyBlob.codehash, validUntil);
    }

    function withdrawalMessage(address owner, uint256 positionId, uint128 amount, uint256 nonce, uint64 validUntil)
        public
        view
        returns (bytes memory)
    {
        return abi.encode(WITHDRAW_DOMAIN, block.chainid, address(this), owner, positionId, amount, nonce, validUntil);
    }

    function claimRecipientMessage(
        uint8 kind,
        uint256 epoch,
        address owner,
        address recipient,
        uint256 nonce,
        uint64 validUntil
    ) public view returns (bytes memory) {
        return abi.encode(
            REWARD_RECIPIENT_DOMAIN, block.chainid, address(this), kind, epoch, owner, recipient, nonce, validUntil
        );
    }

    function registerKey(address keyBlob, uint64 validUntil, bytes calldata signature) external {
        if (ownerKeys[msg.sender].blob != address(0)) revert KeyRegistered();
        if (keyBlob.code.length == 0) revert InvalidKey();
        _verify(keyBlob, validUntil, registrationMessage(msg.sender, keyBlob, validUntil), signature);
        ownerKeys[msg.sender] = OwnerKey(keyBlob, keyBlob.codehash, 0);
        emit KeyRegisteredFor(msg.sender, keyBlob);
    }

    function positionCount(address owner) external view returns (uint256) {
        return positions[owner].length;
    }

    function activeStake(address owner) external view returns (uint128 balance) {
        (balance,) = _latestOwnerStake(owner);
    }

    function stake(uint128 amount, uint8 lockDays) external nonReentrant returns (uint256 positionId) {
        if (block.timestamp < opensAt) revert StakingClosed();
        if (amount == 0) revert InvalidPosition();
        OwnerKey storage key = ownerKeys[msg.sender];
        if (key.blob == address(0) || key.blob.codehash != key.codeHash) revert InvalidKey();
        uint256 lockBalance = uint256(amount) * _lockBonus(lockDays);
        uint64 slot = _nextSlot();
        uint64 unlockAt = uint64(block.timestamp + uint256(lockDays) * 1 days);

        uint256 priorBalance = token.balanceOf(address(this));
        if (
            !token.transferFrom(msg.sender, address(this), amount)
                || token.balanceOf(address(this)) != priorBalance + amount
        ) {
            revert TokenTransferFailed();
        }

        if (!isStakeOwner[msg.sender]) {
            isStakeOwner[msg.sender] = true;
            owners.push(RegisteredOwner(msg.sender, slot));
        }
        positionId = positions[msg.sender].length;
        positions[msg.sender].push(StakePosition(amount, unlockAt, lockDays));
        (uint128 priorStake, uint256 priorLock) = _latestOwnerStake(msg.sender);
        totalStaked += amount;
        _record(ownerHistory[msg.sender], slot, priorStake + amount, priorLock + lockBalance);
        _record(totalHistory, slot, totalStaked, 0);
        emit Staked(msg.sender, positionId, amount, lockDays, unlockAt);
    }

    function withdraw(
        address owner,
        uint256 positionId,
        uint128 amount,
        uint256 expectedNonce,
        uint64 validUntil,
        bytes calldata signature
    ) external nonReentrant {
        if (positionId >= positions[owner].length || amount == 0) revert InvalidPosition();
        StakePosition storage position = positions[owner][positionId];
        if (amount > position.amount) revert InvalidPosition();
        if (block.timestamp < position.unlockAt) revert StillLocked();
        _authorize(
            owner,
            expectedNonce,
            validUntil,
            withdrawalMessage(owner, positionId, amount, expectedNonce, validUntil),
            signature
        );
        position.amount -= amount;
        totalStaked -= amount;

        uint64 slot = _nextSlot();
        (uint128 priorStake, uint256 priorLock) = _latestOwnerStake(owner);
        uint256 lockBalance = uint256(amount) * _lockBonus(position.lockDays);
        _record(ownerHistory[owner], slot, priorStake - amount, priorLock - lockBalance);
        _record(totalHistory, slot, totalStaked, 0);

        uint256 priorRecipientBalance = token.balanceOf(owner);
        uint256 priorVaultBalance = token.balanceOf(address(this));
        if (
            priorVaultBalance < amount || !token.transfer(owner, amount)
                || token.balanceOf(owner) != priorRecipientBalance + amount
                || token.balanceOf(address(this)) != priorVaultBalance - amount
        ) {
            revert TokenTransferFailed();
        }
        emit StakeWithdrawn(owner, positionId, expectedNonce, amount);
    }

    function epochEnd(uint256 epoch) public view returns (uint256) {
        return uint256(opensAt) + (epoch + 1) * EPOCH_LENGTH;
    }

    function currentEpoch() public view returns (uint256) {
        return _snapshotsElapsed() / SNAPSHOTS_PER_EPOCH;
    }

    function epochStake(uint256 epoch, address owner)
        public
        view
        returns (uint256 tokenSnapshotSum, uint256 nonzeroSnapshots, uint256 lockBonusNumerator)
    {
        (uint256 first, uint256 last) = _epochBounds(epoch);
        if (first >= last) return (0, 0, 0);
        Checkpoint[] storage history = ownerHistory[owner];
        (uint256 beforeStake, uint256 beforeNonzero, uint256 beforeLock) = _prefix(history, first);
        (uint256 afterStake, uint256 afterNonzero, uint256 afterLock) = _prefix(history, last);
        return (afterStake - beforeStake, afterNonzero - beforeNonzero, afterLock - beforeLock);
    }

    function epochTotalStake(uint256 epoch) public view returns (uint256 tokenSnapshotSum) {
        (uint256 first, uint256 last) = _epochBounds(epoch);
        if (first >= last) return 0;
        (uint256 beforeStake,,) = _prefix(totalHistory, first);
        (uint256 afterStake,,) = _prefix(totalHistory, last);
        return afterStake - beforeStake;
    }

    function epochOwnerCount(uint256 epoch) external view returns (uint256) {
        (uint256 first, uint256 last) = _epochBounds(epoch);
        if (first >= last) return 0;
        uint256 low;
        uint256 high = owners.length;
        while (low < high) {
            uint256 middle = (low + high) / 2;
            if (owners[middle].firstSlot <= last) low = middle + 1;
            else high = middle;
        }
        return low;
    }

    function ownerAt(uint256 index) external view returns (address) {
        return owners[index].owner;
    }

    function fundRewards() external payable {
        uint256 epoch = currentEpoch();
        _fund(epoch, msg.value);
        emit RewardsFunded(epoch, msg.value);
    }

    function drawPot(uint256 epoch) public view returns (uint256) {
        return epochFunding[epoch].funds / 5;
    }

    function regularPot(uint256 epoch) public view returns (uint256) {
        return epochFunding[epoch].funds - drawPot(epoch);
    }

    function drawClaimed(uint256 epoch) external view returns (bool) {
        return epochFunding[epoch].drawPaid;
    }

    function epochRolled(uint256 epoch) external view returns (bool) {
        return epochFunding[epoch].rolled;
    }

    function claimRegular(uint256 epoch, address owner) external nonReentrant returns (uint256 amount) {
        return _claimRegular(epoch, owner, owner);
    }

    function claimRegularTo(
        uint256 epoch,
        address owner,
        address recipient,
        uint256 expectedNonce,
        uint64 validUntil,
        bytes calldata signature
    ) external nonReentrant returns (uint256 amount) {
        if (recipient == address(0)) revert InvalidRewardRecipient();
        _authorize(
            owner,
            expectedNonce,
            validUntil,
            claimRecipientMessage(REGULAR_REWARD, epoch, owner, recipient, expectedNonce, validUntil),
            signature
        );
        amount = _claimRegular(epoch, owner, recipient);
        emit RewardRedirected(epoch, owner, recipient, REGULAR_REWARD, expectedNonce);
    }

    function claimDraw(uint256 epoch) external nonReentrant returns (uint256 amount) {
        address selected = _drawWinner(epoch);
        return _claimDraw(epoch, selected, selected);
    }

    function claimDrawTo(
        uint256 epoch,
        address owner,
        address recipient,
        uint256 expectedNonce,
        uint64 validUntil,
        bytes calldata signature
    ) external nonReentrant returns (uint256 amount) {
        if (recipient == address(0)) revert InvalidRewardRecipient();
        _authorize(
            owner,
            expectedNonce,
            validUntil,
            claimRecipientMessage(DRAW_REWARD, epoch, owner, recipient, expectedNonce, validUntil),
            signature
        );
        if (owner != _drawWinner(epoch)) revert NoRewards();
        amount = _claimDraw(epoch, owner, recipient);
        emit RewardRedirected(epoch, owner, recipient, DRAW_REWARD, expectedNonce);
    }

    function _claimRegular(uint256 epoch, address owner, address recipient) private returns (uint256 amount) {
        if (block.timestamp < epochEnd(epoch)) revert EpochOpen();
        if (regularClaimed[epoch][owner] || epochFunding[epoch].rolled) revert AlreadyClaimed();
        (uint256 userWeight,,) = epochStake(epoch, owner);
        if (userWeight == 0) revert NoRewards();
        amount = regularPot(epoch) * userWeight / epochTotalStake(epoch);
        if (amount == 0) revert NoRewards();
        regularClaimed[epoch][owner] = true;
        _pay(recipient, amount);
        emit RegularClaimed(epoch, owner, amount);
    }

    function _drawWinner(uint256 epoch) private view returns (address) {
        if (block.timestamp < epochEnd(epoch)) revert EpochOpen();
        EpochFunding storage funding = epochFunding[epoch];
        if (funding.drawPaid || funding.rolled) revert AlreadyClaimed();
        return draw.winner(address(this), epoch);
    }

    function _claimDraw(uint256 epoch, address selected, address recipient) private returns (uint256 amount) {
        (uint256 userWeight,,) = epochStake(epoch, selected);
        amount = drawPot(epoch);
        if (userWeight == 0 || amount == 0) revert NoRewards();
        epochFunding[epoch].drawPaid = true;
        _pay(recipient, amount);
        emit DrawClaimed(epoch, selected, amount);
    }

    function rollEmptyEpoch(uint256 epoch) external {
        if (block.timestamp < epochEnd(epoch)) revert EpochOpen();
        EpochFunding storage funding = epochFunding[epoch];
        if (funding.rolled) revert AlreadyClaimed();
        if (epochTotalStake(epoch) != 0 || funding.funds == 0) revert InvalidFunding();
        funding.rolled = true;
        uint256 destination = currentEpoch();
        _fund(destination, funding.funds);
        emit RewardsRolled(epoch, destination, funding.funds);
    }

    function _fund(uint256 epoch, uint256 amount) private {
        uint256 nextFunds = uint256(epochFunding[epoch].funds) + amount;
        if (amount == 0 || nextFunds > type(uint112).max) revert InvalidFunding();
        epochFunding[epoch].funds = uint112(nextFunds);
    }

    function _authorize(
        address owner,
        uint256 expectedNonce,
        uint64 validUntil,
        bytes memory message,
        bytes calldata signature
    ) private {
        OwnerKey storage key = ownerKeys[owner];
        if (expectedNonce != key.nonce) revert InvalidNonce();
        if (key.blob == address(0) || key.blob.codehash != key.codeHash) revert InvalidKey();
        _verify(key.blob, validUntil, message, signature);
        key.nonce = expectedNonce + 1;
    }

    function _verify(address blob, uint64 validUntil, bytes memory message, bytes calldata signature) private view {
        if (block.timestamp > validUntil) revert IntentExpired();
        if (signature.length != ML_DSA_44_SIGNATURE_LENGTH || !verifier.verify(blob, message, signature)) {
            revert InvalidSignature();
        }
    }

    function _pay(address owner, uint256 amount) private {
        (bool success,) = owner.call{value: amount}("");
        if (!success) revert RewardTransferFailed();
    }

    function _latestOwnerStake(address owner) private view returns (uint128 balance, uint256 lockBalance) {
        Checkpoint[] storage history = ownerHistory[owner];
        if (history.length == 0) return (0, 0);
        Checkpoint storage latest = history[history.length - 1];
        return (latest.balance, latest.lockBalance);
    }

    function _record(Checkpoint[] storage history, uint64 slot, uint128 balance, uint256 lockBalance) private {
        if (history.length == 0) {
            history.push(Checkpoint(slot, balance, lockBalance, 0, 0, 0));
            return;
        }
        Checkpoint storage previous = history[history.length - 1];
        if (previous.slot == slot) {
            previous.balance = balance;
            previous.lockBalance = lockBalance;
            return;
        }
        uint256 distance = uint256(slot) - previous.slot;
        (uint256 stakeSum, uint256 activeSum, uint256 lockSum) = _extend(previous, distance);
        history.push(Checkpoint(slot, balance, lockBalance, stakeSum, activeSum, lockSum));
    }

    function _prefix(Checkpoint[] storage history, uint256 endingSlot)
        private
        view
        returns (uint256, uint256, uint256)
    {
        uint256 low;
        uint256 high = history.length;
        while (low < high) {
            uint256 middle = (low + high) / 2;
            if (history[middle].slot <= endingSlot) low = middle + 1;
            else high = middle;
        }
        if (low == 0) return (0, 0, 0);
        Checkpoint storage previous = history[low - 1];
        return _extend(previous, endingSlot - previous.slot + 1);
    }

    function _extend(Checkpoint storage checkpoint, uint256 distance)
        private
        view
        returns (uint256 total, uint256 nonzero, uint256 lockSum)
    {
        total = checkpoint.cumulativeStake + uint256(checkpoint.balance) * distance;
        nonzero = checkpoint.cumulativeNonzero + (checkpoint.balance == 0 ? 0 : distance);
        lockSum = checkpoint.cumulativeLock + checkpoint.lockBalance * distance;
    }

    function _epochBounds(uint256 epoch) private view returns (uint256 baseline, uint256 lastSnapshot) {
        baseline = epoch * SNAPSHOTS_PER_EPOCH;
        uint256 finalSlot = baseline + SNAPSHOTS_PER_EPOCH;
        uint256 observed = _snapshotsElapsed();
        lastSnapshot = observed < finalSlot ? observed : finalSlot;
    }

    function _snapshotsElapsed() private view returns (uint256) {
        if (block.timestamp < opensAt) return 0;
        return (block.timestamp - opensAt) / SNAPSHOT_INTERVAL;
    }

    function _nextSlot() private view returns (uint64) {
        // A mutation at a snapshot timestamp affects the following snapshot.
        return uint64(_snapshotsElapsed() + 1);
    }

    function _lockBonus(uint8 lockDays) private pure returns (uint256) {
        if (lockDays == 0) return 0;
        if (lockDays == 7) return 1000;
        if (lockDays == 15) return 2000;
        revert InvalidLock();
    }
}
