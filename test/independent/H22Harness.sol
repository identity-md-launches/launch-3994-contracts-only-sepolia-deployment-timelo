// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH22} from "../../src/TimeLockMerkleDropH22.sol";

/// @dev A Merkle tree in the heap layout `@openzeppelin/merkle-tree` publishes: node 0 is the root, the
/// children of `i` are `2i + 1` and `2i + 2`, and the leaves fill the end of the array.
library HeapTree {
    function build(bytes32[] memory leaves) internal pure returns (bytes32[] memory nodes) {
        uint256 n = leaves.length;
        nodes = new bytes32[](2 * n - 1);
        for (uint256 i; i < n; ++i) {
            nodes[nodes.length - 1 - i] = leaves[i];
        }
        for (uint256 i = n - 1; i > 0; --i) {
            (bytes32 a, bytes32 b) = (nodes[2 * i - 1], nodes[2 * i]);
            nodes[i - 1] = a < b ? keccak256(bytes.concat(a, b)) : keccak256(bytes.concat(b, a));
        }
    }

    function proofOf(bytes32[] memory nodes, uint256 leafNumber) internal pure returns (bytes32[] memory proof) {
        uint256 start = nodes.length - 1 - leafNumber;
        uint256 depth;
        for (uint256 i = start; i > 0; i = (i - 1) / 2) {
            ++depth;
        }
        proof = new bytes32[](depth);
        uint256 at;
        for (uint256 i = start; i > 0; i = (i - 1) / 2) {
            proof[at++] = nodes[i % 2 == 0 ? i - 1 : i + 1];
        }
    }
}

/// @notice What the independent suite shares. Every expected value is written out from the brief, never read
/// from the contract under test.
///
/// The leaves behind the production root were not supplied, so a claim that has to succeed runs on `vault`:
/// the shipped *creation* code with the root literal replaced by the root of a tree built here, deployed
/// with CREATE so that the real constructor runs. `shipped` is the untouched contract.
abstract contract H22Harness is Test {
    uint256 internal constant UNLOCK = 1_798_729_200;
    uint256 internal constant EXPIRY = 1_798_815_600;
    bytes32 internal constant PRODUCTION_ROOT = 0x8070c0dfd46d59574bc398927a87ba039048cf3c9df79f4aba694330a20e5fc7;
    /// @dev The owner this launch names (README, "Deployment parameters").
    address internal constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    uint256 internal constant LEAVES = 13; // not a power of two: proofs of two lengths

    TimeLockMerkleDropH22 internal shipped;
    TimeLockMerkleDropH22 internal vault;
    bytes32[] internal nodes;

    function _setUpVaults() internal {
        shipped = new TimeLockMerkleDropH22();
        bytes32[] memory leaves = new bytes32[](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            leaves[i] = _leafFor(i);
        }
        nodes = HeapTree.build(leaves);
        vault = _deployWithRoot(nodes[0]);
    }

    function _holder(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("holder", i)))));
    }

    function _leafFor(uint256 i) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(i, _holder(i)))));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory) {
        return HeapTree.proofOf(nodes, i);
    }

    function _deployWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH22 deployed) {
        bytes memory code = type(TimeLockMerkleDropH22).creationCode;
        bytes32 production = PRODUCTION_ROOT;
        uint256 swaps;
        assembly ("memory-safe") {
            let end := add(code, mload(code))
            for { let p := add(code, 32) } iszero(gt(p, end)) { p := add(p, 1) } {
                if eq(mload(p), production) {
                    mstore(p, root)
                    swaps := add(swaps, 1)
                }
            }
            deployed := create(0, add(code, 32), mload(code))
        }
        require(swaps != 0, "harness: the brief's root is not in the creation code");
        require(address(deployed) != address(0), "harness: deployment failed");
        require(deployed.MERKLE_ROOT() == root, "harness: root not replaced");
    }

    function _assertUntouched(TimeLockMerkleDropH22 drop, uint256 index, bytes32 leaf) internal view {
        assertFalse(drop.isClaimed(index), "index must stay free");
        assertFalse(drop.isLeafClaimed(leaf), "leaf must stay unspent");
        _assertRecord(drop, index, address(0), 0, 0);
    }

    function _assertRecord(TimeLockMerkleDropH22 drop, uint256 index, address who, bytes32 leaf, uint256 at)
        internal
        view
    {
        (address claimant, bytes32 recorded, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, who, "claimant");
        assertEq(recorded, leaf, "leaf");
        assertEq(claimedAt, at, "claimedAt");
    }
}
