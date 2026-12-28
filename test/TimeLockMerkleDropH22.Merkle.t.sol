// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @notice Real multi-level proofs. The leaves behind the production root are not part of this
/// repository, so these tests run the shipped runtime bytecode with only its root swapped for the root of
/// a tree built here (`DropFixture._cloneWithRoot`).
contract TimeLockMerkleDropH22MerkleTest is DropFixture {
    uint256 internal constant LEAF_COUNT = 11; // odd on purpose: proofs of different lengths

    TimeLockMerkleDropH22 internal drop;
    bytes32[] internal leaves;

    function setUp() public {
        leaves = _leaves(LEAF_COUNT);
        drop = _cloneWithRoot(_treeRoot(leaves), "drop with test root");
    }

    function test_cloneKeepsEverythingButTheRoot() public view {
        assertEq(drop.MERKLE_ROOT(), _treeRoot(leaves));
        assertTrue(drop.MERKLE_ROOT() != ROOT);
        assertEq(drop.DROP_HOUR(), DROP_HOUR);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.symbol(), "TLMD22");
    }

    function test_everyLeafVerifiesAndClaimsOnce() public {
        for (uint256 i; i < LEAF_COUNT; ++i) {
            bytes32[] memory proof = _treeProof(leaves, i);
            assertTrue(drop.verifyLeaf(leaves[i], proof), "leaf verifies");

            uint256 timestamp = UNLOCK_AT + i * 7000;
            vm.warp(timestamp);
            vm.expectEmit(true, true, true, true, address(drop));
            emit TimeLockMerkleDropH22.DropClaimed(22, i, _account(i), leaves[i], uint64(timestamp));
            vm.prank(_account(i));
            drop.claim(i, leaves[i], proof);

            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(i);
            assertEq(claimant, _account(i));
            assertEq(leaf, leaves[i]);
            assertEq(claimedAt, timestamp);

            vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
            vm.prank(_account(i));
            drop.claim(i, leaves[i], proof);
        }
        assertFalse(drop.isClaimed(LEAF_COUNT));
    }

    function test_realProofRespectsTheClock() public {
        bytes32[] memory proof = _treeProof(leaves, 4);

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        drop.claim(4, leaves[4], proof);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        drop.claim(4, leaves[4], proof);

        vm.warp(EXPIRES_AT - 1);
        drop.claim(4, leaves[4], proof);
        assertTrue(drop.isClaimed(4));
    }

    function test_wrongLeafOrProofIsRejected() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _treeProof(leaves, 2);

        // another leaf with this proof
        assertFalse(drop.verifyLeaf(leaves[3], proof));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, leaves[3], proof);

        // a leaf that is not in the tree
        bytes32 outsider = keccak256(bytes.concat(keccak256(abi.encode(uint256(2), address(0xBAD)))));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, outsider, proof);

        // the undoubled inner hash of a real leaf
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, keccak256(abi.encode(uint256(2), _account(2))), proof);

        // a tampered sibling
        bytes32[] memory tampered = _treeProof(leaves, 2);
        tampered[1] = bytes32(uint256(tampered[1]) ^ 1);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, leaves[2], tampered);

        // a truncated proof
        bytes32[] memory truncated = new bytes32[](proof.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = proof[i];
        }
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, leaves[2], truncated);

        // an over-long proof
        bytes32[] memory extended = new bytes32[](proof.length + 1);
        for (uint256 i; i < proof.length; ++i) {
            extended[i] = proof[i];
        }
        extended[proof.length] = keccak256("extra");
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, leaves[2], extended);

        // no proof at all
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, leaves[2], new bytes32[](0));

        // the production root means nothing to a tree it is not the root of
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, ROOT, new bytes32[](0));

        assertFalse(drop.isClaimed(2));
        drop.claim(2, leaves[2], proof);
        assertTrue(drop.isClaimed(2));
    }

    /// @dev Documents the interface as specified: the contract checks that a leaf is in the tree, not
    /// which index or caller it belongs to. Binding those is the job of whoever reads the records (README).
    function test_leafIsNotBoundToIndexOrCaller() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _treeProof(leaves, 6);

        vm.prank(_account(6));
        drop.claim(6, leaves[6], proof);

        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        drop.claim(1000, leaves[6], proof);

        (address claimant, bytes32 leaf,) = drop.claimRecord(1000);
        assertEq(claimant, stranger);
        assertEq(leaf, leaves[6]);

        // and, as with any OpenZeppelin MerkleProof tree, the root itself verifies with an empty proof
        assertTrue(drop.verifyLeaf(drop.MERKLE_ROOT(), new bytes32[](0)));
    }

    function testFuzz_anyTreeAnyLeaf(uint256 countSeed, uint256 positionSeed, uint256 timeSeed, uint256 index) public {
        uint256 count = bound(countSeed, 1, 40);
        uint256 position = bound(positionSeed, 0, count - 1);
        uint256 timestamp = bound(timeSeed, UNLOCK_AT, EXPIRES_AT - 1);

        bytes32[] memory tree = _leaves(count);
        TimeLockMerkleDropH22 fuzzed = _cloneWithRoot(_treeRoot(tree), "drop with fuzzed root");
        bytes32[] memory proof = _treeProof(tree, position);
        assertTrue(fuzzed.verifyLeaf(tree[position], proof));

        vm.warp(timestamp);
        vm.prank(_account(position));
        fuzzed.claim(index, tree[position], proof);

        assertTrue(fuzzed.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = fuzzed.claimRecord(index);
        assertEq(claimant, _account(position));
        assertEq(leaf, tree[position]);
        assertEq(claimedAt, timestamp);

        // a leaf from outside the tree fails with the same proof
        bytes32 outsider = keccak256(bytes.concat(keccak256(abi.encode(count, _account(count)))));
        assertFalse(fuzzed.verifyLeaf(outsider, proof));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        fuzzed.claim(index == 0 ? 1 : index - 1, outsider, proof);
    }
}
