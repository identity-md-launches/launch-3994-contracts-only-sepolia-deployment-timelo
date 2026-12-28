// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Stands in for the owner as a contract that tries to sweep again while being paid.
contract ReentrantOwner {
    TimeLockMerkleDropH22 internal immutable DROP;
    bytes4 public reentryError;
    bool public reentered;

    constructor(TimeLockMerkleDropH22 drop) {
        DROP = drop;
    }

    function sweep() external {
        DROP.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        try DROP.sweepAfterExpiry(payable(address(this))) {
            reentered = true;
        } catch (bytes memory reason) {
            reentryError = bytes4(reason);
        }
    }
}

/// @dev A recipient that cannot take ETH.
contract RejectingRecipient {}

/// @notice The contract as it ships (`drop`), and, for every test in which a claim has to succeed, its
/// runtime bytecode with only the root swapped for a tree built here (`treeDrop`): the leaves behind the
/// production root are not in this repository, and nothing can be claimed from the root alone.
contract TimeLockMerkleDropH22Test is DropFixture {
    uint256 internal constant LEAF_COUNT = 8;

    TimeLockMerkleDropH22 internal drop;
    TimeLockMerkleDropH22 internal treeDrop;
    bytes32[] internal leaves;
    uint256 internal nextLeaf;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH22();
        leaves = _leaves(LEAF_COUNT);
        treeDrop = _cloneWithRoot(_treeRoot(leaves), "drop with test root");
    }

    /// @dev Claims `index` on the test tree with the next unused leaf and its proof; returns that leaf.
    /// The n-th call in a test uses `leaves[n - 1]`.
    function _claim(address who, uint256 index) internal returns (bytes32 leaf) {
        uint256 position = nextLeaf++;
        leaf = leaves[position];
        bytes32[] memory proof = _treeProof(leaves, position);
        vm.prank(who);
        treeDrop.claim(index, leaf, proof);
    }

    // ------------------------------------------------------------ constants and views

    function test_constantsMatchTheBrief() public view {
        assertEq(drop.DROP_HOUR(), 22);
        assertEq(drop.UNLOCK_AT(), 1_798_729_200);
        assertEq(drop.EXPIRES_AT(), 1_798_815_600);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400, "window is exactly 24 hours");
        assertEq(drop.MERKLE_ROOT(), 0x8070c0dfd46d59574bc398927a87ba039048cf3c9df79f4aba694330a20e5fc7);
        assertEq(drop.symbol(), "TLMD22");
        assertEq(drop.totalSupply(), 0);
    }

    function test_ownerIsTheLaunchOwnerAndNeverTheDeployer() public view {
        assertEq(drop.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertEq(drop.OWNER(), drop.owner());
        assertTrue(drop.owner() != address(this), "deployer is not owner");
        assertTrue(drop.owner() != tx.origin, "tx.origin is not owner");
    }

    function testFuzz_constructorNeverRevertsOnTheClock(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH22 fresh = new TimeLockMerkleDropH22();
        assertEq(fresh.totalSupply(), 0);
        assertEq(fresh.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function test_constructorWorksBeforeDuringAndAfterTheWindow() public {
        uint256[5] memory times = [uint256(0), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(new TimeLockMerkleDropH22().symbol(), "TLMD22");
        }
    }

    function test_isWindowOpenAtTheBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen(), "one second early");
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen(), "at unlock");
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen(), "last second");
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen(), "at expiry");
        vm.warp(EXPIRES_AT + 365 days);
        assertFalse(drop.isWindowOpen(), "long after");
    }

    function testFuzz_isWindowOpenFollowsTheClock(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(drop.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function test_unclaimedIndexReadsEmpty() public view {
        assertFalse(drop.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(7);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function test_verifyLeafIgnoresClockAndRejectsUnknownLeaves() public {
        assertTrue(drop.verifyLeaf(ROOT, _noProof()), "single-node proof");
        assertFalse(drop.verifyLeaf(keccak256("not a leaf"), _noProof()));
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("sibling");
        assertFalse(drop.verifyLeaf(ROOT, proof), "root with a sibling is not the root");
        vm.warp(EXPIRES_AT + 1);
        assertTrue(drop.verifyLeaf(ROOT, _noProof()), "view works after expiry");
    }

    function testFuzz_verifyLeafMatchesOpenZeppelin(bytes32 leaf, bytes32[] calldata proof) public view {
        assertEq(drop.verifyLeaf(leaf, proof), MerkleProof.verify(proof, ROOT, leaf));
    }

    // ------------------------------------------------------------ claim: the clock

    function test_claimRevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        _claim(alice, 0);
        assertFalse(treeDrop.isClaimed(0));
        assertFalse(treeDrop.isLeafClaimed(leaves[0]));

        // the shipped contract answers with the clock too, whatever is presented
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        vm.prank(alice);
        drop.claim(0, ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function test_claimSucceedsAtUnlock() public {
        vm.warp(UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(treeDrop));
        emit TimeLockMerkleDropH22.DropClaimed(22, 5, alice, leaves[0], uint64(UNLOCK_AT));
        _claim(alice, 5);

        assertTrue(treeDrop.isClaimed(5));
        assertTrue(treeDrop.isLeafClaimed(leaves[0]));
        (address claimant, bytes32 leaf, uint64 claimedAt) = treeDrop.claimRecord(5);
        assertEq(claimant, alice);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_claimSucceedsInTheLastSecond() public {
        vm.warp(EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(treeDrop));
        emit TimeLockMerkleDropH22.DropClaimed(22, 9, bob, leaves[0], uint64(EXPIRES_AT - 1));
        _claim(bob, 9);

        assertTrue(treeDrop.isClaimed(9));
        assertTrue(treeDrop.isLeafClaimed(leaves[0]));
        (address claimant, bytes32 leaf, uint64 claimedAt) = treeDrop.claimRecord(9);
        assertEq(claimant, bob);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_claimRevertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        _claim(alice, 0);
        assertFalse(treeDrop.isClaimed(0));
        assertFalse(treeDrop.isLeafClaimed(leaves[0]));

        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vm.prank(alice);
        drop.claim(0, ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function test_claimRevertsLongAfterExpiry() public {
        vm.warp(EXPIRES_AT + 3650 days);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        _claim(alice, 0);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        drop.claim(0, ROOT, _noProof());
    }

    function test_clockIsCheckedBeforeProofAndDuplicate() public {
        bytes32[] memory proof = _treeProof(leaves, 0);

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        treeDrop.claim(0, keccak256("bad leaf"), proof);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        treeDrop.claim(0, leaves[0], _noProof());

        vm.warp(UNLOCK_AT);
        _claim(alice, 0);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        treeDrop.claim(0, leaves[0], proof); // index and leaf already claimed, but the clock answers first
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        treeDrop.claim(1, keccak256("bad leaf"), proof);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        treeDrop.claim(1, leaves[1], _noProof());
    }

    function testFuzz_claimOutcomeFollowsTheClock(uint256 timestamp, uint256 index) public {
        vm.warp(timestamp);
        if (timestamp < UNLOCK_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        } else if (timestamp >= EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        }
        _claim(alice, index);
        bool open = timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT;
        assertEq(treeDrop.isClaimed(index), open);
        assertEq(treeDrop.isLeafClaimed(leaves[0]), open);
    }

    /// @dev The same property, with the timestamps concentrated around both edges of the window.
    function testFuzz_claimOutcomeNearTheBoundaries(uint256 seed, bool nearExpiry, uint256 index) public {
        uint256 edge = nearExpiry ? EXPIRES_AT : UNLOCK_AT;
        uint256 timestamp = bound(seed, edge - 2 hours, edge + 2 hours);
        vm.warp(timestamp);
        bool open = timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT;
        if (timestamp < UNLOCK_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        } else if (timestamp >= EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        }
        _claim(alice, index);
        assertEq(treeDrop.isClaimed(index), open);
        (address claimant,, uint64 claimedAt) = treeDrop.claimRecord(index);
        assertEq(claimant, open ? alice : address(0));
        assertEq(claimedAt, open ? timestamp : 0);
    }

    function testFuzz_claimAnywhereInTheWindowRecordsTheSecond(uint256 seed, uint256 index, address who) public {
        uint256 timestamp = bound(seed, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(treeDrop));
        emit TimeLockMerkleDropH22.DropClaimed(22, index, who, leaves[0], uint64(timestamp));
        _claim(who, index);
        (address claimant, bytes32 leaf, uint64 claimedAt) = treeDrop.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, timestamp);
    }

    // ------------------------------------------------------------ claim: duplicates and the bitmap

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 3);
        bytes32[] memory proof0 = _treeProof(leaves, 0);
        bytes32[] memory proof1 = _treeProof(leaves, 1);

        // the same claim again
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(alice);
        treeDrop.claim(3, leaves[0], proof0);

        // the same index with a leaf nobody has used, from someone else, in the last second
        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(bob);
        treeDrop.claim(3, leaves[1], proof1);

        // A duplicate is refused before the proof is looked at.
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(bob);
        treeDrop.claim(3, keccak256("bad leaf"), _noProof());

        (address claimant, bytes32 leaf, uint64 claimedAt) = treeDrop.claimRecord(3);
        assertEq(claimant, alice, "first claim stands");
        assertEq(leaf, leaves[0], "first leaf stands");
        assertEq(claimedAt, UNLOCK_AT, "first claim time stands");

        // a refused claim spends nothing: bob's leaf still claims a free index
        assertFalse(treeDrop.isLeafClaimed(leaves[1]));
        vm.prank(bob);
        treeDrop.claim(4, leaves[1], proof1);
        assertTrue(treeDrop.isClaimed(4));
    }

    function test_bitmapPacks256IndexesPerWord() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 0);
        _claim(alice, 1);
        _claim(alice, 255);
        _claim(alice, 256);
        _claim(alice, 513);

        // _claimedBitMap is storage slot 0: word n lives at keccak256(abi.encode(n, 0)).
        address at = address(treeDrop);
        assertEq(uint256(vm.load(at, keccak256(abi.encode(uint256(0), uint256(0))))), (1 << 255) | 3);
        assertEq(uint256(vm.load(at, keccak256(abi.encode(uint256(1), uint256(0))))), 1);
        assertEq(uint256(vm.load(at, keccak256(abi.encode(uint256(2), uint256(0))))), 2);

        assertTrue(treeDrop.isClaimed(0) && treeDrop.isClaimed(1) && treeDrop.isClaimed(255));
        assertTrue(treeDrop.isClaimed(256) && treeDrop.isClaimed(513));
        assertFalse(treeDrop.isClaimed(2) || treeDrop.isClaimed(254));
        assertFalse(treeDrop.isClaimed(257) || treeDrop.isClaimed(512));

        // _leafClaimed is storage slot 2: one flag per spent leaf, none for the others.
        for (uint256 i; i < LEAF_COUNT; ++i) {
            assertEq(uint256(vm.load(at, keccak256(abi.encode(leaves[i], uint256(2))))), i < 5 ? 1 : 0);
            assertEq(treeDrop.isLeafClaimed(leaves[i]), i < 5);
        }
    }

    function test_extremeIndexesClaimIndependently() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, type(uint256).max);
        assertTrue(treeDrop.isClaimed(type(uint256).max));
        assertFalse(treeDrop.isClaimed(type(uint256).max - 1));
        assertFalse(treeDrop.isClaimed(type(uint256).max - 256));
        assertFalse(treeDrop.isClaimed(0));
        _claim(bob, type(uint256).max - 1);
        (address claimant,,) = treeDrop.claimRecord(type(uint256).max);
        assertEq(claimant, alice);
    }

    function testFuzz_claimMarksOnlyItsOwnIndex(uint256 index, uint256 other) public {
        vm.assume(index != other);
        vm.warp(UNLOCK_AT);
        _claim(alice, index);
        assertTrue(treeDrop.isClaimed(index));
        assertFalse(treeDrop.isClaimed(other));
        assertTrue(treeDrop.isLeafClaimed(leaves[0]));
        assertFalse(treeDrop.isLeafClaimed(leaves[1]));

        _claim(bob, other);
        (address first, bytes32 firstLeaf,) = treeDrop.claimRecord(index);
        (address second, bytes32 secondLeaf,) = treeDrop.claimRecord(other);
        assertEq(first, alice);
        assertEq(firstLeaf, leaves[0]);
        assertEq(second, bob);
        assertEq(secondLeaf, leaves[1]);

        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        _claim(alice, index);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        _claim(alice, other);
    }

    // ------------------------------------------------------------ claim: one claim per leaf

    function test_spentLeafCannotBeClaimedUnderAnotherIndex() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 0);
        bytes32[] memory proof0 = _treeProof(leaves, 0);
        assertTrue(treeDrop.verifyLeaf(leaves[0], proof0), "the pair still verifies");

        // someone who copied (leaf, proof) from alice's transaction tries every other kind of index
        uint256[5] memory targets = [uint256(1), 2, 1000, 1 << 255, type(uint256).max];
        for (uint256 i; i < targets.length; ++i) {
            vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
            vm.prank(bob);
            treeDrop.claim(targets[i], leaves[0], proof0);
            assertFalse(treeDrop.isClaimed(targets[i]));
            (address claimant, bytes32 leaf, uint64 claimedAt) = treeDrop.claimRecord(targets[i]);
            assertEq(claimant, address(0));
            assertEq(leaf, bytes32(0));
            assertEq(claimedAt, 0);
        }

        // alice cannot stretch her own leaf over a second index either, now or in the last second
        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(alice);
        treeDrop.claim(1, leaves[0], proof0);

        // the participant whose index was aimed at is not in the way of anything
        vm.prank(bob);
        treeDrop.claim(2, leaves[2], _treeProof(leaves, 2));
        (address second,,) = treeDrop.claimRecord(2);
        assertEq(second, bob);
    }

    function test_spentLeafIsRefusedBeforeTheProof() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 0);
        bytes32[] memory junk = new bytes32[](1);
        junk[0] = keccak256("junk");
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        treeDrop.claim(1, leaves[0], junk);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        treeDrop.claim(1, leaves[0], _noProof());
    }

    function test_treeAllowsNoMoreRecordsThanLeaves() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < LEAF_COUNT; ++i) {
            _claim(alice, i);
        }
        // every real leaf is spent: replaying any of them under fresh indexes records nothing
        for (uint256 i; i < LEAF_COUNT; ++i) {
            bytes32[] memory proof = _treeProof(leaves, i);
            vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
            vm.prank(bob);
            treeDrop.claim(LEAF_COUNT + i, leaves[i], proof);
            assertFalse(treeDrop.isClaimed(LEAF_COUNT + i));
        }
    }

    function testFuzz_leafClaimsExactlyOnce(uint256 positionSeed, uint256 index, uint256 other, address copier) public {
        uint256 position = bound(positionSeed, 0, LEAF_COUNT - 1);
        bytes32[] memory proof = _treeProof(leaves, position);
        vm.warp(UNLOCK_AT);

        vm.prank(_account(position));
        treeDrop.claim(index, leaves[position], proof);
        assertTrue(treeDrop.isLeafClaimed(leaves[position]));

        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(copier);
        treeDrop.claim(other, leaves[position], proof);
        assertEq(treeDrop.isClaimed(other), other == index);
        (address claimant,,) = treeDrop.claimRecord(index);
        assertEq(claimant, _account(position));
    }

    // ------------------------------------------------------------ claim: proofs against the real root

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);

        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(0, keccak256("not a leaf"), _noProof());

        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(0, bytes32(0), _noProof());

        bytes32[] memory proof = new bytes32[](2);
        proof[0] = keccak256("a");
        proof[1] = keccak256("b");
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(0, ROOT, proof);
        assertFalse(drop.isClaimed(0), "a failed claim marks nothing");
        assertFalse(drop.isLeafClaimed(ROOT), "a failed claim spends nothing");

        // on the test tree: a failed claim does not block a later valid one for the same index and leaf
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        treeDrop.claim(0, leaves[0], proof);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        treeDrop.claim(0, leaves[0], _noProof());
        assertFalse(treeDrop.isClaimed(0) || treeDrop.isLeafClaimed(leaves[0]));
        _claim(alice, 0);
        assertTrue(treeDrop.isClaimed(0));
    }

    /// @dev `MerkleProof.verify` is true for the root itself with an empty proof. The root is a public
    /// constant, so that must not be a claim: it would let any address occupy any index.
    function test_rootWithEmptyProofIsNotAClaim() public {
        address stranger = makeAddr("stranger");
        assertTrue(drop.verifyLeaf(ROOT, _noProof()), "the view is the plain OpenZeppelin check");

        uint256[3] memory times = [UNLOCK_AT, UNLOCK_AT + 12 hours, EXPIRES_AT - 1];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 index; index < 24; ++index) {
                vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
                vm.prank(stranger);
                drop.claim(index, ROOT, _noProof());
                assertFalse(drop.isClaimed(index));
            }
            vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
            vm.prank(stranger);
            drop.claim(type(uint256).max, ROOT, _noProof());
        }
        assertFalse(drop.isLeafClaimed(ROOT));

        // the same holds for the test tree and its own root
        bytes32 testRoot = treeDrop.MERKLE_ROOT();
        assertTrue(treeDrop.verifyLeaf(testRoot, _noProof()));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(stranger);
        treeDrop.claim(0, testRoot, _noProof());
        assertFalse(treeDrop.isClaimed(0));
    }

    function testFuzz_emptyProofNeverClaims(uint256 seed, uint256 index, bytes32 leaf, address who) public {
        vm.warp(bound(seed, UNLOCK_AT, EXPIRES_AT - 1));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(who);
        drop.claim(index, leaf, _noProof());
        assertFalse(drop.isClaimed(index));

        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(who);
        treeDrop.claim(index, leaf, _noProof());
        assertFalse(treeDrop.isClaimed(index));
    }

    function testFuzz_arbitraryLeafAndProofAreRejected(uint256 index, bytes32 leaf, bytes32[] calldata proof) public {
        vm.assume(proof.length == 0 || MerkleProof.processProof(proof, leaf) != ROOT);
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(alice);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
        assertFalse(drop.isLeafClaimed(leaf));
    }

    // ------------------------------------------------------------ ETH and sweepAfterExpiry

    function test_receivesEthAndClaimsNeverMoveIt() public {
        vm.deal(alice, 3 ether);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.EthReceived(alice, 2 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 2 ether}("");
        assertTrue(ok);

        // a claim moves no ETH, in or out
        vm.deal(address(treeDrop), 2 ether);
        vm.warp(UNLOCK_AT);
        _claim(bob, 0);
        assertEq(address(treeDrop).balance, 2 ether);
        assertEq(bob.balance, 0);

        // claim is not payable and there is no fallback for unknown calls
        bytes memory validClaim = abi.encodeCall(treeDrop.claim, (1, leaves[1], _treeProof(leaves, 1)));
        vm.prank(alice);
        (ok,) = address(treeDrop).call{value: 1 ether}(validClaim);
        assertFalse(ok, "claim takes no ETH");
        vm.prank(alice);
        (ok,) = address(treeDrop).call(validClaim);
        assertTrue(ok, "the same claim without ETH is fine");
        (ok,) = address(drop).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok, "no pause");
        (ok,) = address(drop).call(abi.encodeWithSignature("transferOwnership(address)", alice));
        assertFalse(ok, "no ownership transfer");
    }

    function test_sweepRevertsBeforeExpiryEvenForOwner() public {
        vm.deal(address(drop), 1 ether);
        uint256[4] memory times = [uint256(1), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.expectRevert(TimeLockMerkleDropH22.NotYetExpired.selector);
            vm.prank(OWNER);
            drop.sweepAfterExpiry(treasury);
        }
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepSucceedsAtExpiryForOwner() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.SweptAfterExpiry(treasury, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(address(drop).balance, 0);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweepRevertsForEveryoneElse() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT + 1);

        vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
        vm.prank(alice);
        drop.sweepAfterExpiry(payable(alice));

        vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
        drop.sweepAfterExpiry(treasury); // the deployer has no rights

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
        vm.prank(alice);
        drop.sweepAfterExpiry(payable(alice));

        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepRefusesZeroRecipient() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.ZeroRecipient.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(0)));
        assertEq(address(drop).balance, 1 ether);
    }

    /// @dev A sweep to the vault itself would land in its own `receive`, report success and move nothing.
    function test_sweepRefusesTheVaultItself() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH22.SelfRecipient.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(drop)));
        assertEq(vm.getRecordedLogs().length, 0, "no sweep is reported");
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepRevertsWhenRecipientRefusesAndCanBeRetried() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        address payable refuser = payable(address(new RejectingRecipient()));
        vm.expectRevert(TimeLockMerkleDropH22.SweepFailed.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(refuser);
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweepOfEmptyVaultAndRepeatSweeps() public {
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.SweptAfterExpiry(treasury, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);

        // ETH that arrives after expiry can be swept too
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepCannotBeReentered() public {
        ReentrantOwner template = new ReentrantOwner(drop);
        vm.etch(OWNER, address(template).code);
        ReentrantOwner attacker = ReentrantOwner(payable(OWNER));

        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        attacker.sweep();

        assertFalse(attacker.reentered(), "inner sweep must not run");
        assertEq(attacker.reentryError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_sweepGating(uint256 timestamp, address caller, uint96 balance) public {
        vm.deal(address(drop), balance);
        vm.warp(timestamp);
        bool allowed = caller == OWNER && timestamp >= EXPIRES_AT;
        if (caller != OWNER) {
            vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
        } else if (timestamp < EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.NotYetExpired.selector);
        }
        vm.prank(caller);
        drop.sweepAfterExpiry(treasury);
        assertEq(address(drop).balance, allowed ? 0 : balance);
        assertEq(treasury.balance, allowed ? balance : 0);
    }

    function testFuzz_ownerSweepNearExpiry(uint256 seed, uint96 balance) public {
        uint256 timestamp = bound(seed, EXPIRES_AT - 2 hours, EXPIRES_AT + 2 hours);
        vm.deal(address(drop), balance);
        vm.warp(timestamp);
        if (timestamp < EXPIRES_AT) vm.expectRevert(TimeLockMerkleDropH22.NotYetExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, timestamp >= EXPIRES_AT ? balance : 0);
    }
}
