// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IIglooDrawVerifier {
    function verifyRandomness(uint64 round, bytes calldata signature) external view returns (bytes32);
}

interface IIglooDrawStaking {
    function epochEnd(uint256 epoch) external view returns (uint256);
    function drawPot(uint256 epoch) external view returns (uint256);
    function epochOwnerCount(uint256 epoch) external view returns (uint256);
    function ownerAt(uint256 index) external view returns (address);
    function epochStake(uint256 epoch, address owner) external view returns (uint256, uint256, uint256);
}

contract IglooDraw {
    uint256 private constant GENESIS = 1_727_521_075;
    uint256 private constant BEACON_PERIOD = 3;
    uint256 private constant SNAPSHOTS = 288;
    uint256 private constant AMOUNT_BONUS = 1_500;
    uint256 public constant MAX_BATCH = 32;

    struct Entry {
        address owner;
        uint96 cumulativeWeight;
    }

    struct EpochDraw {
        bool settled;
        address winner;
        uint256 processed;
        Entry[] entries;
    }

    IIglooDrawVerifier public immutable verifier;
    uint256 public immutable amountThreshold;
    uint64 public immutable beaconDelay;
    mapping(address => mapping(uint256 => EpochDraw)) private draws;

    error InvalidConfiguration();
    error InvalidSnapshot();
    error EpochOpen();
    error InvalidBatch();
    error WeightsPending();
    error BeaconPending();

    event DrawSettled(address indexed staking, uint256 indexed epoch, address indexed winner, uint64 round);

    constructor(address verifier_, uint256 amountThreshold_, uint64 beaconDelay_) {
        if (
            verifier_.code.length == 0 || amountThreshold_ == 0 || beaconDelay_ == 0
                || amountThreshold_ > type(uint256).max / (SNAPSHOTS * AMOUNT_BONUS ** 2)
        ) revert InvalidConfiguration();
        verifier = IIglooDrawVerifier(verifier_);
        amountThreshold = amountThreshold_;
        beaconDelay = beaconDelay_;
    }

    /// @notice Indexes the next set of owners from the vault's closed and immutable epoch.
    function process(address staking, uint256 epoch, uint256 limit) external {
        if (limit == 0 || limit > MAX_BATCH) revert InvalidBatch();
        IIglooDrawStaking vault = IIglooDrawStaking(staking);
        if (block.timestamp < vault.epochEnd(epoch)) revert EpochOpen();
        EpochDraw storage draw = draws[staking][epoch];
        if (draw.settled) return;

        uint256 count = vault.epochOwnerCount(epoch);
        if (count == 0 || vault.drawPot(epoch) == 0) {
            _settle(draw, staking, epoch, address(0), 0);
            return;
        }

        uint256 first = draw.processed;
        uint256 stop = first + limit;
        if (stop > count) stop = count;
        uint96 runningWeight = _totalWeight(draw.entries);
        uint256 thresholdSum = amountThreshold * SNAPSHOTS;
        for (uint256 i = first; i < stop; ++i) {
            address owner = vault.ownerAt(i);
            (uint256 sum, uint256 occupied, uint256 lockBonus) = vault.epochStake(epoch, owner);
            if (sum == 0) continue;
            runningWeight += _weight(sum, occupied, lockBonus, thresholdSum);
            draw.entries.push(Entry(owner, runningWeight));
        }
        draw.processed = stop;
        if (stop == count && runningWeight == 0) _settle(draw, staking, epoch, address(0), 0);
    }

    /// @notice Settles the immutable epoch using only its prescribed canonical beacon round.
    function settle(address staking, uint256 epoch, bytes calldata signature) external returns (address) {
        EpochDraw storage draw = draws[staking][epoch];
        if (draw.settled) return draw.winner;

        IIglooDrawStaking vault = IIglooDrawStaking(staking);
        if (block.timestamp < vault.epochEnd(epoch)) revert EpochOpen();
        uint256 count = vault.epochOwnerCount(epoch);
        if (count == 0 || vault.drawPot(epoch) == 0) {
            _settle(draw, staking, epoch, address(0), 0);
            return address(0);
        }
        if (draw.processed != count) revert WeightsPending();
        uint64 round = beaconRound(staking, epoch);
        if (block.timestamp < GENESIS + (uint256(round) - 1) * BEACON_PERIOD) revert BeaconPending();
        bytes32 randomness = verifier.verifyRandomness(round, signature);

        uint256 total = _totalWeight(draw.entries);
        uint256 ticket =
            uint256(keccak256(abi.encode(randomness, block.chainid, address(this), staking, epoch))) % total;
        address selected = _entryAt(draw.entries, ticket);
        _settle(draw, staking, epoch, selected, round);
        return selected;
    }

    function winner(address staking, uint256 epoch) external view returns (address) {
        return draws[staking][epoch].winner;
    }

    function beaconRound(address staking, uint256 epoch) public view returns (uint64) {
        uint256 at = IIglooDrawStaking(staking).epochEnd(epoch) + beaconDelay;
        if (at <= GENESIS) return 1;
        uint256 round = (at - GENESIS + BEACON_PERIOD - 1) / BEACON_PERIOD + 1;
        if (round > type(uint64).max) revert InvalidConfiguration();
        return uint64(round);
    }

    function drawStatus(address staking, uint256 epoch)
        external
        view
        returns (uint256 processed, uint256 ownerCount, uint256 totalWeight, bool settled)
    {
        EpochDraw storage draw = draws[staking][epoch];
        return
            (
                draw.processed,
                IIglooDrawStaking(staking).epochOwnerCount(epoch),
                _totalWeight(draw.entries),
                draw.settled
            );
    }

    function _weight(uint256 sum, uint256 occupied, uint256 lockBonus, uint256 thresholdSum)
        private
        pure
        returns (uint96)
    {
        uint256 lockWeight = lockBonus / sum;
        if (occupied == 0 || occupied > SNAPSHOTS || lockWeight > 2_000) revert InvalidSnapshot();
        uint256 amountWeight = sum >= thresholdSum ? AMOUNT_BONUS : _scaledSqrt(sum * AMOUNT_BONUS ** 2 / thresholdSum);
        return uint96(10_000 + amountWeight + 1_000 * occupied / SNAPSHOTS + lockWeight);
    }

    function _scaledSqrt(uint256 value) private pure returns (uint256 left) {
        uint256 right = AMOUNT_BONUS;
        while (left < right) {
            uint256 middle = (left + right + 1) / 2;
            if (middle * middle <= value) left = middle;
            else right = middle - 1;
        }
    }

    function _totalWeight(Entry[] storage entries) private view returns (uint96) {
        uint256 length = entries.length;
        return length == 0 ? 0 : entries[length - 1].cumulativeWeight;
    }

    function _entryAt(Entry[] storage entries, uint256 ticket) private view returns (address) {
        uint256 low;
        uint256 high = entries.length - 1;
        while (low < high) {
            uint256 middle = low + (high - low) / 2;
            if (ticket < entries[middle].cumulativeWeight) high = middle;
            else low = middle + 1;
        }
        return entries[low].owner;
    }

    function _settle(EpochDraw storage draw, address staking, uint256 epoch, address selected, uint64 round) private {
        draw.settled = true;
        draw.winner = selected;
        emit DrawSettled(staking, epoch, selected, round);
    }
}
