// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPostQuantumVerifier, ML_DSA_44_SIGNATURE_LENGTH} from "../PostQuantumAccount.sol";

interface IIglooBuybackToken {
    function balanceOf(address owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function burn(uint256 amount) external;
}

interface IIglooBuybackAdapter {
    function buy(address token, uint256 minTokensOut, uint64 expiry) external payable;
}

contract IglooBuybackBurner {
    struct BuybackResult {
        bytes32 authorizationHash;
        uint256 hypeSpent;
        uint256 tokensBurned;
    }

    error InvalidDependency();
    error UnauthorizedFunding();
    error InvalidOperation();
    error OperationConflict();
    error IntentExpired();
    error InvalidKey();
    error InvalidSignature();
    error InvalidAdapter();
    error InsufficientBudget();
    error InsufficientOutput();
    error InvalidBurn();
    error ReentrantExecution();

    event BuybackFunded(uint256 amount);
    event BuybackBurned(bytes32 indexed operationId, uint256 hypeSpent, uint256 tokensBurned);

    bytes32 private constant BUYBACK_DOMAIN = keccak256("IGLOO_ELYSIUM_BUYBACK_V1");

    address public immutable token;
    address public immutable adapter;
    address public immutable verifier;
    address public immutable buybackKeyBlob;
    address public immutable splitter;
    bytes32 private immutable adapterHash;
    bytes32 private immutable keyHash;

    uint256 public availableHype;
    mapping(bytes32 => BuybackResult) public buybacks;
    bool private executing;

    constructor(address token_, address adapter_, address verifier_, address buybackKeyBlob_, address splitter_) {
        if (
            token_.code.length == 0 || adapter_.code.length == 0 || verifier_.code.length == 0
                || buybackKeyBlob_.code.length == 0 || splitter_ == address(0)
        ) revert InvalidDependency();

        token = token_;
        adapter = adapter_;
        verifier = verifier_;
        buybackKeyBlob = buybackKeyBlob_;
        splitter = splitter_;
        adapterHash = adapter_.codehash;
        keyHash = buybackKeyBlob_.codehash;
    }

    function fundBuyback() external payable {
        if (msg.sender != splitter) revert UnauthorizedFunding();
        if (executing) revert ReentrantExecution();
        if (msg.value == 0) revert InvalidOperation();
        availableHype += msg.value;
        emit BuybackFunded(msg.value);
    }

    function buybackAuthorizationMessage(bytes32 operationId, uint256 hypeIn, uint256 minTokensOut, uint64 expiry)
        public
        view
        returns (bytes memory)
    {
        return abi.encode(
            BUYBACK_DOMAIN, block.chainid, address(this), token, adapter, operationId, hypeIn, minTokensOut, expiry
        );
    }

    function buybackAndBurn(
        bytes32 operationId,
        uint256 hypeIn,
        uint256 minTokensOut,
        uint64 expiry,
        bytes calldata signature
    ) external returns (uint256 tokensBurned) {
        if (executing) revert ReentrantExecution();
        if (operationId == bytes32(0) || hypeIn == 0 || minTokensOut == 0) revert InvalidOperation();
        bytes memory message = buybackAuthorizationMessage(operationId, hypeIn, minTokensOut, expiry);
        bytes32 authorizationHash = keccak256(message);
        BuybackResult storage result = buybacks[operationId];

        if (result.authorizationHash != bytes32(0)) {
            if (result.authorizationHash != authorizationHash) revert OperationConflict();
            return result.tokensBurned;
        }
        if (block.timestamp > expiry) revert IntentExpired();
        if (hypeIn > availableHype) revert InsufficientBudget();
        if (signature.length != ML_DSA_44_SIGNATURE_LENGTH) revert InvalidSignature();
        if (buybackKeyBlob.codehash != keyHash) revert InvalidKey();
        if (adapter.codehash != adapterHash) revert InvalidAdapter();
        if (!IPostQuantumVerifier(verifier).verify(buybackKeyBlob, message, signature)) revert InvalidSignature();

        executing = true;
        availableHype -= hypeIn;
        result.authorizationHash = authorizationHash;
        result.hypeSpent = hypeIn;
        tokensBurned = _buyAndBurn(hypeIn, minTokensOut, expiry);
        result.tokensBurned = tokensBurned;
        executing = false;
        emit BuybackBurned(operationId, hypeIn, tokensBurned);
    }

    function _buyAndBurn(uint256 hypeIn, uint256 minTokensOut, uint64 expiry) private returns (uint256 amount) {
        IIglooBuybackToken buybackToken = IIglooBuybackToken(token);
        uint256 tokensBefore = buybackToken.balanceOf(address(this));
        IIglooBuybackAdapter(adapter).buy{value: hypeIn}(token, minTokensOut, expiry);
        uint256 tokensAfter = buybackToken.balanceOf(address(this));
        if (tokensAfter < tokensBefore || tokensAfter - tokensBefore < minTokensOut) revert InsufficientOutput();

        amount = tokensAfter - tokensBefore;
        uint256 supplyBefore = buybackToken.totalSupply();
        if (supplyBefore < amount) revert InvalidBurn();
        buybackToken.burn(amount);
        if (
            buybackToken.totalSupply() != supplyBefore - amount || buybackToken.balanceOf(address(this)) != tokensBefore
        ) revert InvalidBurn();
    }
}
