// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPostQuantumVerifier, ML_DSA_44_SIGNATURE_LENGTH} from "../PostQuantumAccount.sol";

interface IIglooRevenueStaking {
    function fundRewards() external payable;
}

interface IIglooRevenueBurner {
    function splitter() external view returns (address);
    function fundBuyback() external payable;
}

contract IglooRevenueIngress {
    error InvalidRelayMarker();

    event RelayMarked(bytes32 indexed marker, address indexed sender);

    address private immutable splitter;

    constructor() {
        splitter = msg.sender;
    }

    function depositRelay(bytes32 marker) external payable {
        if (marker == bytes32(0)) revert InvalidRelayMarker();
        emit RelayMarked(marker, msg.sender);
        _deposit();
    }

    receive() external payable {
        _deposit();
    }

    function _deposit() private {
        IglooRevenueSplitter(splitter).depositFromIngress{value: msg.value}(msg.sender);
    }
}

contract IglooRevenueSplitter {
    enum Source {
        Relay,
        Montra
    }

    struct Deposit {
        address sender;
        Source source;
        bool distributed;
        uint256 amount;
        bytes32 receiptId;
        bytes32 authorizationHash;
        uint256 units;
    }

    error InvalidDependency();
    error UnauthorizedIngress();
    error UnauthorizedMontraSender();
    error InvalidAmount();
    error UnknownDeposit();
    error InvalidReceipt();
    error ReceiptAlreadyUsed();
    error ReceiptConflict();
    error ReceiptNotAttested();
    error IntentExpired();
    error InvalidKey();
    error InvalidSignature();
    error ReentrantExecution();
    error TreasuryPaymentFailed();

    event RevenueReceived(uint256 indexed depositId, Source indexed source, address indexed sender, uint256 amount);
    event RevenueAttested(uint256 indexed depositId, bytes32 indexed receiptId, uint256 amount, uint256 sourceCarry);
    event RevenueDistributed(
        uint256 indexed depositId, bytes32 indexed receiptId, uint256 treasury, uint256 staking, uint256 buyback
    );
    event TreasuryDeferred(uint256 indexed depositId, uint256 amount);
    event TreasuryClaimed(uint256 amount);

    bytes32 private constant REVENUE_DOMAIN = keccak256("IGLOO_ELYSIUM_REVENUE_V1");
    uint256 private constant TREASURY_DELIVERY_GAS = 30_000;

    address public immutable treasury;
    address public immutable staking;
    address public immutable burner;
    address public immutable verifier;
    address public immutable relayKeyBlob;
    address public immutable montraKeyBlob;
    address public immutable montraSender;
    address public immutable relayIngress;
    address public immutable montraIngress;
    bytes32 private immutable relayKeyHash;
    bytes32 private immutable montraKeyHash;

    uint256 public depositCount;
    uint256 public treasuryCredit;
    mapping(uint256 => Deposit) public deposits;
    mapping(bytes32 => uint256) public receiptDeposit;
    mapping(Source => uint256) public sourceCarry;
    bool private distributing;

    constructor(
        address treasury_,
        address staking_,
        address burner_,
        address verifier_,
        address relayKeyBlob_,
        address montraKeyBlob_,
        address montraSender_
    ) {
        if (
            treasury_ == address(0) || treasury_ == staking_ || treasury_ == burner_ || staking_ == burner_
                || staking_.code.length == 0 || burner_.code.length == 0 || verifier_.code.length == 0
                || relayKeyBlob_.code.length == 0 || montraKeyBlob_.code.length == 0 || montraSender_ == address(0)
                || IIglooRevenueBurner(burner_).splitter() != address(this)
        ) revert InvalidDependency();

        treasury = treasury_;
        staking = staking_;
        burner = burner_;
        verifier = verifier_;
        relayKeyBlob = relayKeyBlob_;
        montraKeyBlob = montraKeyBlob_;
        montraSender = montraSender_;
        relayKeyHash = relayKeyBlob_.codehash;
        montraKeyHash = montraKeyBlob_.codehash;
        relayIngress = address(new IglooRevenueIngress());
        montraIngress = address(new IglooRevenueIngress());
    }

    function depositFromIngress(address sender) external payable {
        if (distributing) revert ReentrantExecution();
        Source source;
        if (msg.sender == montraIngress) {
            if (sender != montraSender) revert UnauthorizedMontraSender();
            source = Source.Montra;
        } else if (msg.sender != relayIngress) {
            revert UnauthorizedIngress();
        }
        if (msg.value == 0) revert InvalidAmount();

        uint256 depositId = ++depositCount;
        Deposit storage deposit = deposits[depositId];
        deposit.sender = sender;
        deposit.source = source;
        deposit.amount = msg.value;
        emit RevenueReceived(depositId, source, sender, msg.value);
    }

    function revenueAuthorizationMessage(uint256 depositId, bytes32 receiptId, uint64 expiry)
        public
        view
        returns (bytes memory)
    {
        Deposit storage deposit = deposits[depositId];
        if (deposit.amount == 0) revert UnknownDeposit();
        return abi.encode(
            REVENUE_DOMAIN,
            block.chainid,
            address(this),
            depositId,
            deposit.source,
            deposit.sender,
            deposit.amount,
            receiptId,
            expiry
        );
    }

    function attestRevenue(uint256 depositId, bytes32 receiptId, uint64 expiry, bytes calldata signature) external {
        if (distributing) revert ReentrantExecution();
        if (receiptId == bytes32(0)) revert InvalidReceipt();
        bytes memory message = revenueAuthorizationMessage(depositId, receiptId, expiry);
        bytes32 authorizationHash = keccak256(message);
        Deposit storage deposit = deposits[depositId];

        if (deposit.receiptId != bytes32(0)) {
            if (deposit.authorizationHash != authorizationHash) revert ReceiptConflict();
            return;
        }
        if (receiptDeposit[receiptId] != 0) revert ReceiptAlreadyUsed();
        if (block.timestamp > expiry) revert IntentExpired();
        if (signature.length != ML_DSA_44_SIGNATURE_LENGTH) revert InvalidSignature();

        bool isRelay = deposit.source == Source.Relay;
        address keyBlob = isRelay ? relayKeyBlob : montraKeyBlob;
        bytes32 keyHash = isRelay ? relayKeyHash : montraKeyHash;
        if (keyBlob.codehash != keyHash) revert InvalidKey();
        if (!IPostQuantumVerifier(verifier).verify(keyBlob, message, signature)) revert InvalidSignature();

        uint256 combined = deposit.amount + sourceCarry[deposit.source];
        uint256 carry = combined % 10;
        deposit.receiptId = receiptId;
        deposit.authorizationHash = authorizationHash;
        deposit.units = combined / 10;
        receiptDeposit[receiptId] = depositId;
        sourceCarry[deposit.source] = carry;
        emit RevenueAttested(depositId, receiptId, deposit.amount, carry);
    }

    function distribute(uint256 depositId) external {
        if (distributing) revert ReentrantExecution();
        Deposit storage deposit = deposits[depositId];
        if (deposit.receiptId == bytes32(0)) revert ReceiptNotAttested();
        if (deposit.distributed) return;

        uint256 treasuryShare = deposit.units * 5;
        uint256 stakingShare = deposit.units * 3;
        uint256 buybackShare = deposit.units * 2;
        deposit.distributed = true;
        if (deposit.units != 0) {
            distributing = true;
            (bool treasuryPaid,) = treasury.call{value: treasuryShare, gas: TREASURY_DELIVERY_GAS}("");
            if (!treasuryPaid) {
                treasuryCredit += treasuryShare;
                emit TreasuryDeferred(depositId, treasuryShare);
            }
            IIglooRevenueStaking(staking).fundRewards{value: stakingShare}();
            IIglooRevenueBurner(burner).fundBuyback{value: buybackShare}();
            distributing = false;
        }
        emit RevenueDistributed(depositId, deposit.receiptId, treasuryShare, stakingShare, buybackShare);
    }

    function claimTreasury() external {
        if (distributing) revert ReentrantExecution();
        uint256 amount = treasuryCredit;
        if (amount == 0) return;

        distributing = true;
        treasuryCredit = 0;
        (bool delivered,) = treasury.call{value: amount}("");
        if (!delivered) revert TreasuryPaymentFailed();
        distributing = false;
        emit TreasuryClaimed(amount);
    }
}
