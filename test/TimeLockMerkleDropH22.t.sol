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

/// @notice The contract as it ships, with its baked-in root.
contract TimeLockMerkleDropH22Test is DropFixture {
    TimeLockMerkleDropH22 internal drop;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH22();
    }

    function _claim(address who, uint256 index) internal {
        vm.prank(who);
        drop.claim(index, ROOT, _noProof());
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
        vm.prank(alice);
        drop.claim(0, ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function test_claimSucceedsAtUnlock() public {
        vm.warp(UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.DropClaimed(22, 5, alice, ROOT, uint64(UNLOCK_AT));
        _claim(alice, 5);

        assertTrue(drop.isClaimed(5));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(5);
        assertEq(claimant, alice);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_claimSucceedsInTheLastSecond() public {
        vm.warp(EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.DropClaimed(22, 9, bob, ROOT, uint64(EXPIRES_AT - 1));
        _claim(bob, 9);

        assertTrue(drop.isClaimed(9));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(9);
        assertEq(claimant, bob);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_claimRevertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vm.prank(alice);
        drop.claim(0, ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function test_claimRevertsLongAfterExpiry() public {
        vm.warp(EXPIRES_AT + 3650 days);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        drop.claim(0, ROOT, _noProof());
    }

    function test_clockIsCheckedBeforeProofAndDuplicate() public {
        bytes32[] memory proof = _noProof();

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        drop.claim(0, keccak256("bad leaf"), proof);

        vm.warp(UNLOCK_AT);
        _claim(alice, 0);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        drop.claim(0, ROOT, proof); // already claimed, but the clock answers first
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        drop.claim(1, keccak256("bad leaf"), proof);
    }

    function testFuzz_claimOutcomeFollowsTheClock(uint256 timestamp, uint256 index) public {
        vm.warp(timestamp);
        if (timestamp < UNLOCK_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        } else if (timestamp >= EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        }
        _claim(alice, index);
        assertEq(drop.isClaimed(index), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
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
        assertEq(drop.isClaimed(index), open);
        (address claimant,, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, open ? alice : address(0));
        assertEq(claimedAt, open ? timestamp : 0);
    }

    function testFuzz_claimAnywhereInTheWindowRecordsTheSecond(uint256 seed, uint256 index, address who) public {
        uint256 timestamp = bound(seed, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.DropClaimed(22, index, who, ROOT, uint64(timestamp));
        _claim(who, index);
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, timestamp);
    }

    // ------------------------------------------------------------ claim: duplicates and the bitmap

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 3);

        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(alice);
        drop.claim(3, ROOT, _noProof());

        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(bob);
        drop.claim(3, ROOT, _noProof());

        // A duplicate is refused before the proof is looked at.
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(bob);
        drop.claim(3, keccak256("bad leaf"), _noProof());

        (address claimant,, uint64 claimedAt) = drop.claimRecord(3);
        assertEq(claimant, alice, "first claim stands");
        assertEq(claimedAt, UNLOCK_AT, "first claim time stands");
    }

    function test_bitmapPacks256IndexesPerWord() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 0);
        _claim(alice, 1);
        _claim(alice, 255);
        _claim(alice, 256);
        _claim(alice, 513);

        // _claimedBitMap is storage slot 0: word n lives at keccak256(abi.encode(n, 0)).
        assertEq(uint256(vm.load(address(drop), keccak256(abi.encode(uint256(0), uint256(0))))), (1 << 255) | 3);
        assertEq(uint256(vm.load(address(drop), keccak256(abi.encode(uint256(1), uint256(0))))), 1);
        assertEq(uint256(vm.load(address(drop), keccak256(abi.encode(uint256(2), uint256(0))))), 2);

        assertTrue(drop.isClaimed(0) && drop.isClaimed(1) && drop.isClaimed(255));
        assertTrue(drop.isClaimed(256) && drop.isClaimed(513));
        assertFalse(drop.isClaimed(2) || drop.isClaimed(254) || drop.isClaimed(257) || drop.isClaimed(512));
    }

    function test_extremeIndexesClaimIndependently() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, type(uint256).max);
        assertTrue(drop.isClaimed(type(uint256).max));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
        assertFalse(drop.isClaimed(type(uint256).max - 256));
        assertFalse(drop.isClaimed(0));
        _claim(bob, type(uint256).max - 1);
        (address claimant,,) = drop.claimRecord(type(uint256).max);
        assertEq(claimant, alice);
    }

    function testFuzz_claimMarksOnlyItsOwnIndex(uint256 index, uint256 other) public {
        vm.assume(index != other);
        vm.warp(UNLOCK_AT);
        _claim(alice, index);
        assertTrue(drop.isClaimed(index));
        assertFalse(drop.isClaimed(other));

        _claim(bob, other);
        (address first,,) = drop.claimRecord(index);
        (address second,,) = drop.claimRecord(other);
        assertEq(first, alice);
        assertEq(second, bob);

        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        drop.claim(index, ROOT, _noProof());
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        drop.claim(other, ROOT, _noProof());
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
        _claim(alice, 0); // and does not block a later valid one
        assertTrue(drop.isClaimed(0));
    }

    function testFuzz_arbitraryLeafAndProofAreRejected(uint256 index, bytes32 leaf, bytes32[] calldata proof) public {
        vm.assume(MerkleProof.processProof(proof, leaf) != ROOT);
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vm.prank(alice);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    // ------------------------------------------------------------ ETH and sweepAfterExpiry

    function test_receivesEthAndClaimsNeverMoveIt() public {
        vm.deal(alice, 3 ether);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH22.EthReceived(alice, 2 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 2 ether}("");
        assertTrue(ok);

        vm.warp(UNLOCK_AT);
        _claim(bob, 0);
        assertEq(address(drop).balance, 2 ether);
        assertEq(bob.balance, 0);

        // claim is not payable and there is no fallback for unknown calls
        vm.prank(alice);
        (ok,) = address(drop).call{value: 1 ether}(abi.encodeCall(drop.claim, (1, ROOT, _noProof())));
        assertFalse(ok, "claim takes no ETH");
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
