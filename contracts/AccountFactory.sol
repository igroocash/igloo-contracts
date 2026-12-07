// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IPostQuantumVerifier, ML_DSA_44_SIGNATURE_LENGTH, PostQuantumAccount} from "./PostQuantumAccount.sol";

contract AccountFactory {
    error InvalidDependency();
    error InvalidOwnerKey();
    error InvalidSignature();
    error UnregisteredAccount();

    bytes32 private constant CREATE_DOMAIN = keccak256("IGROO_CREATE_V1");

    address public immutable verifier;
    address public immutable coreWriter;
    address public immutable usdc;
    mapping(address => bool) public isAccount;

    constructor(address verifier_, address coreWriter_, address usdc_) {
        if (verifier_ == address(0) || coreWriter_ == address(0) || usdc_ == address(0)) {
            revert InvalidDependency();
        }
        verifier = verifier_;
        coreWriter = coreWriter_;
        usdc = usdc_;
    }

    function createAccount(address initialKey, bytes32 salt, bytes calldata signature) external returns (address) {
        if (initialKey == address(0) || initialKey.code.length == 0) revert InvalidOwnerKey();
        if (signature.length != ML_DSA_44_SIGNATURE_LENGTH) revert InvalidSignature();
        bytes memory message = abi.encode(CREATE_DOMAIN, block.chainid, address(this), initialKey, salt);
        if (!IPostQuantumVerifier(verifier).verify(initialKey, message, signature)) revert InvalidSignature();

        address account = predictAccount(initialKey, salt);
        if (account.code.length != 0) {
            if (!isAccount[account]) revert UnregisteredAccount();
            return account;
        }

        account = address(new PostQuantumAccount{salt: salt}(verifier, coreWriter, usdc, initialKey));
        isAccount[account] = true;
        return account;
    }

    function predictAccount(address initialKey, bytes32 salt) public view returns (address) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(type(PostQuantumAccount).creationCode, abi.encode(verifier, coreWriter, usdc, initialKey))
        );
        bytes32 create2Hash = keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash));
        return address(uint160(uint256(create2Hash)));
    }
}
