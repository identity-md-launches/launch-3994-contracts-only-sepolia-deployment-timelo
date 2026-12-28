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

            // the leaf is spent: it records nothing under an index nobody has claimed
            assertTrue(drop.isLeafClaimed(leaves[i]));
            vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
            vm.prank(_account(i));
            drop.claim(LEAF_COUNT + i, leaves[i], proof);
        }
        for (uint256 i = LEAF_COUNT; i < 2 * LEAF_COUNT; ++i) {
            assertFalse(drop.isClaimed(i));
        }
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

        // and this tree's own root, which anyone can read, is not a claim either
        bytes32 ownRoot = drop.MERKLE_ROOT();
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(2, ownRoot, new bytes32[](0));

        assertFalse(drop.isClaimed(2));
        drop.claim(2, leaves[2], proof);
        assertTrue(drop.isClaimed(2));
    }

    /// @dev A (leaf, proof) pair is public once it has been in a transaction. It must not record a second
    /// claim, for its holder or for anyone who copied it, under any index.
    function test_publishedLeafCannotBeReplayed() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _treeProof(leaves, 6);

        vm.prank(_account(6));
        drop.claim(6, leaves[6], proof);

        address stranger = makeAddr("stranger");
        uint256[4] memory targets = [uint256(2), 1000, 1 << 255, type(uint256).max];
        for (uint256 i; i < targets.length; ++i) {
            vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
            vm.prank(stranger);
            drop.claim(targets[i], leaves[6], proof);
            assertFalse(drop.isClaimed(targets[i]));
        }

        // participant 2, whose index was aimed at, claims it with their own leaf
        vm.prank(_account(2));
        drop.claim(2, leaves[2], _treeProof(leaves, 2));
        (address claimant, bytes32 leaf,) = drop.claimRecord(2);
        assertEq(claimant, _account(2));
        assertEq(leaf, leaves[2]);
    }

    /// @dev A tree of one leaf has that leaf as its root, and the only proof for it is the empty one, which
    /// `claim` refuses. Such a tree gates nothing (its leaf is the public root), so the drop needs a tree of
    /// at least two leaves (README, "Assumptions").
    function test_singleLeafTreeHasNoClaim() public {
        bytes32[] memory single = _leaves(1);
        TimeLockMerkleDropH22 lone = _cloneWithRoot(_treeRoot(single), "drop with a one-leaf tree");
        assertEq(lone.MERKLE_ROOT(), single[0]);
        assertTrue(lone.verifyLeaf(single[0], new bytes32[](0)));

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(_account(0));
        lone.claim(0, single[0], new bytes32[](0));
        assertFalse(lone.isClaimed(0));
    }

    /// @dev Pins down what the contract still does not do, so nobody mistakes it for something stronger.
    /// It cannot derive a leaf from the index and the caller, because it does not know how the requester's
    /// leaves are encoded (README, "What a claim record does and does not prove"). So:
    ///   - a leaf that has not been spent yet claims for whoever presents it first, under any free index;
    ///   - an interior node of the tree, with the upper part of a published proof, verifies like a leaf.
    /// Each of those values is spent by its first claim like any leaf.
    function test_whatTheContractStillCannotBind() public {
        vm.warp(UNLOCK_AT);
        address copier = makeAddr("copier");

        // participant 6's pending claim is copied and lands first: the copier holds index 6 and the leaf
        bytes32[] memory proof6 = _treeProof(leaves, 6);
        vm.prank(copier);
        drop.claim(6, leaves[6], proof6);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(_account(6));
        drop.claim(6, leaves[6], proof6);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(_account(6));
        drop.claim(4242, leaves[6], proof6);
        (address claimant,,) = drop.claimRecord(6);
        assertEq(claimant, copier);

        // the parent of leaves 0 and 1, with the rest of leaf 0's proof, is accepted once
        bytes32[] memory proof0 = _treeProof(leaves, 0);
        bytes32 parent = _hashPair(leaves[0], leaves[1]);
        bytes32[] memory upper = new bytes32[](proof0.length - 1);
        for (uint256 i; i < upper.length; ++i) {
            upper[i] = proof0[i + 1];
        }
        vm.prank(copier);
        drop.claim(1000, parent, upper);
        assertTrue(drop.isClaimed(1000));
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(copier);
        drop.claim(1001, parent, upper);

        // neither stops participant 0 from claiming their own index with their own leaf
        vm.prank(_account(0));
        drop.claim(0, leaves[0], proof0);
        (claimant,,) = drop.claimRecord(0);
        assertEq(claimant, _account(0));
    }

    function testFuzz_anyTreeAnyLeaf(uint256 countSeed, uint256 positionSeed, uint256 timeSeed, uint256 index) public {
        uint256 count = bound(countSeed, 2, 40);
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

        // the leaf is spent: it records nothing under another index, for anyone
        uint256 other = index == type(uint256).max ? 0 : index + 1;
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        fuzzed.claim(other, tree[position], proof);
        assertFalse(fuzzed.isClaimed(other));

        // a leaf from outside the tree fails with the same proof
        bytes32 outsider = keccak256(bytes.concat(keccak256(abi.encode(count, _account(count)))));
        assertFalse(fuzzed.verifyLeaf(outsider, proof));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        fuzzed.claim(index == 0 ? 1 : index - 1, outsider, proof);
    }
}
