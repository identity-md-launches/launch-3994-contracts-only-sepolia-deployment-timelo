// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH22} from "../../src/TimeLockMerkleDropH22.sol";

/// @notice Shared values and helpers. The drop's parameters are restated here from the brief rather than
/// read from the contract, so a constant changed in `src/` fails the tests instead of following along.
abstract contract DropFixture is Test {
    uint8 internal constant DROP_HOUR = 22;
    uint256 internal constant UNLOCK_AT = 1_798_729_200; // 2026-12-31T15:00:00Z
    uint256 internal constant EXPIRES_AT = 1_798_815_600; // 2027-01-01T15:00:00Z
    bytes32 internal constant ROOT = 0x8070c0dfd46d59574bc398927a87ba039048cf3c9df79f4aba694330a20e5fc7;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev The one (leaf, proof) pair that verifies against the baked-in root without knowing the tree:
    /// the root itself with an empty proof, which is how OpenZeppelin's `MerkleProof.verify` treats a
    /// single-node tree. The tests of the deployed bytecode's clock and bookkeeping use it; real
    /// multi-level proofs are exercised in `TimeLockMerkleDropH22.Merkle.t.sol`.
    function _noProof() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @dev The contract's own runtime bytecode with every occurrence of the baked-in root replaced by
    /// `newRoot`, placed at a fresh address. Everything but the root is the code that ships.
    function _cloneWithRoot(bytes32 newRoot, string memory label) internal returns (TimeLockMerkleDropH22 clone) {
        bytes memory code = address(new TimeLockMerkleDropH22()).code;
        bytes32 oldRoot = ROOT;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == oldRoot) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), newRoot)
                }
                ++replaced;
                i += 31;
            }
        }
        assertGt(replaced, 0, "root not found in runtime bytecode");
        address at = makeAddr(label);
        vm.etch(at, code);
        clone = TimeLockMerkleDropH22(payable(at));
        assertEq(clone.MERKLE_ROOT(), newRoot, "clone root");
    }

    // ---- a minimal sorted-pair keccak256 Merkle tree, the layout OpenZeppelin's MerkleProof verifies ----

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _nextLayer(bytes32[] memory layer) internal pure returns (bytes32[] memory next) {
        next = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            next[i] = 2 * i + 1 < layer.length ? _hashPair(layer[2 * i], layer[2 * i + 1]) : layer[2 * i];
        }
    }

    function _treeRoot(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory layer = leaves;
        while (layer.length > 1) layer = _nextLayer(layer);
        return layer[0];
    }

    function _treeProof(bytes32[] memory leaves, uint256 position) internal pure returns (bytes32[] memory proof) {
        bytes32[] memory buffer = new bytes32[](256);
        uint256 length;
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            uint256 sibling = position ^ 1;
            if (sibling < layer.length) buffer[length++] = layer[sibling];
            layer = _nextLayer(layer);
            position >>= 1;
        }
        proof = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            proof[i] = buffer[i];
        }
    }

    function _account(uint256 i) internal pure returns (address) {
        return address(uint160(0xA11CE00000 + i));
    }

    /// @dev Double-hashed (index, account) leaves, as OpenZeppelin's StandardMerkleTree builds them.
    function _leaves(uint256 count) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(i, _account(i)))));
        }
    }
}
