// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/*
 * Parts adapted from Randamu's bls-solidity, Copyright (c) 2025 Randamu.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

contract IglooDrandVerifier {
    uint256 private constant FIELD = 21888242871839275222246405745257275088696311157297823662689037894645226208583;
    bytes private constant DOMAIN = "BLS_SIG_BN254G1_XMD:KECCAK-256_SVDW_RO_NUL_";

    // RFC 9380 SVDW constants for BN254 with Z = 1.
    uint256 private constant SVDW_C2 = 0x183227397098d014dc2822db40c0ac2ecbc0b548b438e5469e10460b6c3e7ea3;
    uint256 private constant SVDW_C3 = 0x16789af3a83522eb353c98fc6b36d713d5d8d1cc5dffffffa;
    uint256 private constant SVDW_C4 = 0x10216f7ba065e00de81ac1e7808072c9dd2b2385cd7b438469602eb24829a9bd;

    error InvalidRound();
    error InvalidSignature();
    error CurveOperationFailed();

    /// @notice Verifies one League of Entropy evmnet round and returns drand's beacon randomness.
    function verifyRandomness(uint64 round, bytes calldata signature) external view returns (bytes32) {
        if (round == 0) revert InvalidRound();
        if (signature.length != 64) revert InvalidSignature();
        (uint256 x, uint256 y) = abi.decode(signature, (uint256, uint256));
        if (x >= FIELD || y >= FIELD || mulmod(y, y, FIELD) != _curveEquation(x)) revert InvalidSignature();

        (uint256 messageX, uint256 messageY) = _hashToPoint(keccak256(abi.encodePacked(round)));

        // EIP-197 encodes a G2 coordinate's imaginary component first.
        // The two pairs use the negative G2 generator and the pinned evmnet public key respectively.
        uint256[12] memory pairs = [
            x,
            y,
            11559732032986387107991004021392285783925812861821192530917403151452391805634,
            10857046999023057135944570762232829481370756359578518086990519993285655852781,
            17805874995975841540914202342111839520379459829704422454583296818431106115052,
            13392588948715843804641432497768002650278120570034223513918757245338268106653,
            messageX,
            messageY,
            0x7e1d1d335df83fa98462005690372c643340060d205306a9aa8106b6bd0b382,
            0x557ec32c2ad488e4d4f6008f89a346f18492092ccc0d594610de2732c8b808f,
            0x95685ae3a85ba243747b1b2f426049010f6b73a0cf1d389351d5aaaa1047f6,
            0x297d3a4f9749b33eb2d904c9d9ebf17224150ddd7abd7567a9bec6c74480ee0b
        ];
        bool success;
        uint256 result;
        assembly ("memory-safe") {
            success := staticcall(gas(), 0x08, pairs, 384, 0, 32)
            success := and(success, eq(returndatasize(), 32))
            result := mload(0)
        }
        if (!success) revert CurveOperationFailed();
        if (result != 1) revert InvalidSignature();
        return sha256(signature);
    }

    function _hashToPoint(bytes32 message) private view returns (uint256 x, uint256 y) {
        // RFC 9380 expand_message_xmd uses Keccak-256 with a 136-byte hash block.
        bytes memory domain = abi.encodePacked(DOMAIN, uint8(DOMAIN.length));
        bytes32 b0 = keccak256(abi.encodePacked(new bytes(136), message, uint16(96), uint8(0), domain));
        bytes32 b1 = keccak256(abi.encodePacked(b0, uint8(1), domain));
        bytes32 b2 = keccak256(abi.encodePacked(b0 ^ b1, uint8(2), domain));
        bytes32 b3 = keccak256(abi.encodePacked(b0 ^ b2, uint8(3), domain));
        uint256 halfWord = 1 << 128;
        // Interpret the two consecutive 48-byte strings as big-endian field elements.
        uint256 u0 = addmod(mulmod(uint256(b1), halfWord, FIELD), uint256(b2) >> 128, FIELD);
        uint256 u1 = addmod(mulmod(mulmod(uint128(uint256(b2)), halfWord, FIELD), halfWord, FIELD), uint256(b3), FIELD);
        (uint256 x0, uint256 y0) = _mapToPoint(u0);
        (uint256 x1, uint256 y1) = _mapToPoint(u1);

        uint256[4] memory points = [x0, y0, x1, y1];
        bool success;
        assembly ("memory-safe") {
            success := staticcall(gas(), 0x06, points, 128, 0, 64)
            success := and(success, eq(returndatasize(), 64))
            x := mload(0)
            y := mload(32)
        }
        if (!success) revert CurveOperationFailed();
    }

    function _mapToPoint(uint256 u) private view returns (uint256 x, uint256 y) {
        uint256 tv1 = mulmod(mulmod(u, u, FIELD), 4, FIELD);
        uint256 tv2 = addmod(1, tv1, FIELD);
        tv1 = addmod(1, FIELD - tv1, FIELD);
        uint256 inverse = _modExp(mulmod(tv1, tv2, FIELD), FIELD - 2);
        uint256 tv5 = mulmod(mulmod(mulmod(u, tv1, FIELD), inverse, FIELD), SVDW_C3, FIELD);
        uint256 x1 = addmod(SVDW_C2, FIELD - tv5, FIELD);
        uint256 x2 = addmod(SVDW_C2, tv5, FIELD);

        bool found;
        x = x1;
        (y, found) = _root(_curveEquation(x));
        if (!found) {
            x = x2;
            (y, found) = _root(_curveEquation(x));
        }
        if (!found) {
            uint256 tv8 = mulmod(mulmod(tv2, tv2, FIELD), inverse, FIELD);
            x = addmod(1, mulmod(SVDW_C4, mulmod(tv8, tv8, FIELD), FIELD), FIELD);
            (y, found) = _root(_curveEquation(x));
            if (!found) revert CurveOperationFailed();
        }
        if ((u & 1) != (y & 1)) y = FIELD - y;
    }

    function _curveEquation(uint256 x) private pure returns (uint256) {
        return addmod(mulmod(mulmod(x, x, FIELD), x, FIELD), 3, FIELD);
    }

    function _root(uint256 value) private view returns (uint256 root, bool found) {
        root = _modExp(value, (FIELD + 1) / 4);
        found = mulmod(root, root, FIELD) == value;
    }

    function _modExp(uint256 base, uint256 exponent) private view returns (uint256 result) {
        uint256[6] memory input = [uint256(32), 32, 32, base, exponent, FIELD];
        bool success;
        assembly ("memory-safe") {
            success := staticcall(gas(), 0x05, input, 192, 0, 32)
            success := and(success, eq(returndatasize(), 32))
            result := mload(0)
        }
        if (!success) revert CurveOperationFailed();
    }
}
