// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

uint256 constant ML_DSA_44_SIGNATURE_LENGTH = 2420;

interface IPostQuantumVerifier {
    function verify(address pkBlob, bytes calldata message, bytes calldata signature) external view returns (bool);
}

interface ICoreWriter {
    function sendRawAction(bytes calldata action) external;
}

interface INativeUsdc {
    function transfer(address recipient, uint256 amount) external returns (bool);
}

contract PostQuantumAccount {
    error InvalidDependency();
    error InvalidOwnerKey();
    error InvalidNonce();
    error IntentExpired();
    error InvalidSignature();
    error InvalidReplacementProof();
    error InvalidAction();
    error ReentrantExecution();
    error UsdcTransferFailed();

    event CoreActionForwarded(bytes32 indexed intentHash, uint256 indexed nonce, uint24 indexed action);
    event OwnerKeyRotated(bytes32 indexed intentHash, uint256 indexed nonce, address indexed replacement);

    bytes32 private constant ACTION_DOMAIN = keccak256("IGROO_ACTION_V1");
    bytes32 private constant ROTATION_DOMAIN = keccak256("IGROO_ROTATE_V1");
    bytes32 private constant ORDER_ID_DOMAIN = keccak256("IGROO_ORDER_ID_V1");
    uint256 private constant ROTATION_PAYLOAD_LENGTH = 2528;
    uint8 private constant CORE = 1;
    uint8 private constant WITHDRAW = 2;
    uint8 private constant ROTATE = 3;
    uint24 private constant LIMIT_ORDER = 1;

    address public immutable verifier;
    address public immutable coreWriter;
    address public immutable usdc;
    address public ownerKey;
    bool private executing;
    uint256 public nonce;
    bytes32 private ownerKeyCodeHash;

    struct ValidatedAction {
        uint24 coreAction;
        address target;
        uint256 amount;
        bytes replacementProof;
    }

    constructor(address verifier_, address coreWriter_, address usdc_, address initialKey_) {
        if (verifier_ == address(0) || coreWriter_ == address(0) || usdc_ == address(0)) {
            revert InvalidDependency();
        }
        if (initialKey_ == address(0) || initialKey_.code.length == 0) revert InvalidOwnerKey();
        verifier = verifier_;
        coreWriter = coreWriter_;
        usdc = usdc_;
        ownerKey = initialKey_;
        ownerKeyCodeHash = initialKey_.codehash;
    }

    function execute(
        uint8 kind,
        bytes calldata payload,
        uint256 expectedNonce,
        uint64 validUntil,
        bytes calldata signature
    ) external {
        if (executing) revert ReentrantExecution();
        if (expectedNonce != nonce) revert InvalidNonce();
        if (block.timestamp > validUntil) revert IntentExpired();
        if (signature.length != ML_DSA_44_SIGNATURE_LENGTH) revert InvalidSignature();
        if (ownerKey.codehash != ownerKeyCodeHash) revert InvalidOwnerKey();

        ValidatedAction memory action = _validateAction(kind, payload);
        bytes memory message = abi.encode(
            ACTION_DOMAIN, block.chainid, address(this), expectedNonce, validUntil, kind, keccak256(payload)
        );

        executing = true;
        if (!IPostQuantumVerifier(verifier).verify(ownerKey, message, signature)) revert InvalidSignature();
        if (kind == ROTATE) {
            _verifyReplacement(action.target, expectedNonce, validUntil, action.replacementProof);
        }
        nonce = expectedNonce + 1;

        if (kind == CORE) {
            if (action.coreAction == LIMIT_ORDER) _validateClientOrderId(payload, expectedNonce);
            ICoreWriter(coreWriter).sendRawAction(payload);
            emit CoreActionForwarded(keccak256(message), expectedNonce, action.coreAction);
        } else if (kind == WITHDRAW) {
            if (!INativeUsdc(usdc).transfer(action.target, action.amount)) revert UsdcTransferFailed();
        } else {
            ownerKey = action.target;
            ownerKeyCodeHash = action.target.codehash;
            emit OwnerKeyRotated(keccak256(message), expectedNonce, action.target);
        }

        executing = false;
    }

    function _validateAction(uint8 kind, bytes calldata payload) private view returns (ValidatedAction memory action) {
        if (kind == CORE) {
            if (payload.length < 4 || payload.length > 228 || payload[0] != 0x01) revert InvalidAction();
            action.coreAction = uint24(bytes3(payload[1:4]));
            if (payload.length != _coreActionLength(action.coreAction)) revert InvalidAction();
        } else if (kind == WITHDRAW) {
            if (payload.length != 64) revert InvalidAction();
            (action.target, action.amount) = abi.decode(payload, (address, uint256));
            if (action.target == address(0) || action.amount == 0) revert InvalidAction();
        } else if (kind == ROTATE) {
            if (payload.length != ROTATION_PAYLOAD_LENGTH) revert InvalidAction();
            (action.target, action.replacementProof) = abi.decode(payload, (address, bytes));
            if (
                action.replacementProof.length != ML_DSA_44_SIGNATURE_LENGTH
                    || keccak256(payload) != keccak256(abi.encode(action.target, action.replacementProof))
            ) revert InvalidAction();
            if (action.target == address(0) || action.target.code.length == 0) revert InvalidOwnerKey();
        } else {
            revert InvalidAction();
        }
    }

    function _verifyReplacement(address replacement, uint256 currentNonce, uint64 validUntil, bytes memory proof)
        private
        view
    {
        bytes memory message =
            abi.encode(ROTATION_DOMAIN, block.chainid, address(this), currentNonce, validUntil, ownerKey, replacement);
        if (!IPostQuantumVerifier(verifier).verify(replacement, message, proof)) revert InvalidReplacementProof();
    }

    function _validateClientOrderId(bytes calldata payload, uint256 orderNonce) private view {
        bytes32 digest = keccak256(abi.encode(ORDER_ID_DOMAIN, block.chainid, address(this), orderNonce));
        uint128 orderId = uint128(bytes16(digest));
        if (orderId == 0 || uint256(bytes32(payload[196:228])) != uint256(orderId)) revert InvalidAction();
    }

    function _coreActionLength(uint24 action) private pure returns (uint256) {
        if (action == LIMIT_ORDER) return 228;
        if (action == 6) return 100;
        if (action == 13) return 196;
        if (action == 7 || action == 10 || action == 11 || action == 16) return 68;
        return 0;
    }
}
