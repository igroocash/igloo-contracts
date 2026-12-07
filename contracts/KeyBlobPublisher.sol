// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Deploys immutable public-key data at a deterministic address.
/// @dev A signer must independently derive and compare its key data before authorizing the address.
contract KeyBlobPublisher {
    error BadBlobFormat();
    error PublicationFailed();

    uint256 public constant BLOB_SIZE = 20_545;

    event KeyBlobPublished(bytes32 indexed blobHash, address indexed blobAddress);

    function publish(bytes calldata blob) external returns (address blobAddress) {
        bytes32 blobHash = _blobHash(blob);
        bytes memory initializer = _initializer(blob);
        blobAddress = _address(blobHash, initializer);
        if (blobAddress.codehash == blobHash) return blobAddress;

        address deployed;
        assembly ("memory-safe") {
            deployed := create2(0, add(initializer, 0x20), mload(initializer), blobHash)
        }
        if (deployed == address(0) || deployed != blobAddress || deployed.codehash != blobHash) {
            revert PublicationFailed();
        }
        emit KeyBlobPublished(blobHash, deployed);
    }

    function predict(bytes calldata blob) external view returns (address) {
        return _address(_blobHash(blob), _initializer(blob));
    }

    function _blobHash(bytes calldata blob) private pure returns (bytes32) {
        if (blob.length != BLOB_SIZE || blob[0] != 0x00) revert BadBlobFormat();
        return keccak256(blob);
    }

    function _initializer(bytes calldata blob) private pure returns (bytes memory) {
        // Copy the bytes after this ten-byte initializer to memory and return them as runtime code.
        return abi.encodePacked(hex"61", bytes2(uint16(BLOB_SIZE)), hex"80600a3d393df3", blob);
    }

    function _address(bytes32 blobHash, bytes memory initializer) private view returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), blobHash, keccak256(initializer)))))
        );
    }
}
