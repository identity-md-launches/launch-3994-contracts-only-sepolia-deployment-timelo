// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Drives the vault through random claims, deposits, sweeps and time steps, and keeps its own books.
contract DropHandler is Test {
    uint256 internal constant UNLOCK_AT = 1_798_729_200;
    uint256 internal constant EXPIRES_AT = 1_798_815_600;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH22 public immutable DROP;
    bytes32 internal immutable ROOT;
    address payable public immutable RECIPIENT;

    uint256 public now_;
    uint256 public funded;
    uint256 public swept;
    uint256 public sweepsBeforeExpiry;
    uint256 public sweepsByStrangers;
    uint256 public wrongOutcomes;
    uint256 public claimsInWindow;

    uint256[] public claimedIndexes;
    mapping(uint256 index => address claimant) public claimantOf;
    mapping(uint256 index => uint64 claimedAt) public claimedAtOf;

    constructor(TimeLockMerkleDropH22 drop, uint256 start) {
        DROP = drop;
        ROOT = drop.MERKLE_ROOT();
        RECIPIENT = payable(makeAddr("sweep recipient"));
        now_ = start;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndexes.length;
    }

    function step(uint256 seconds_) external {
        now_ += bound(seconds_, 0, 8 hours);
        vm.warp(now_);
    }

    function fund(uint256 amount) external {
        vm.warp(now_);
        amount = bound(amount, 0, 5 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(DROP).call{value: amount}("");
        if (ok) funded += amount;
        else ++wrongOutcomes;
    }

    function claim(uint256 index, uint256 actorSeed, bool badLeaf) external {
        vm.warp(now_);
        index = bound(index, 0, 600);
        address actor = address(uint160(bound(actorSeed, 1, 20) + 0xC1A100));
        bool open = now_ >= UNLOCK_AT && now_ < EXPIRES_AT;
        bool shouldSucceed = open && !DROP.isClaimed(index) && !badLeaf;

        vm.prank(actor);
        try DROP.claim(index, badLeaf ? bytes32(uint256(ROOT) ^ 1) : ROOT, new bytes32[](0)) {
            if (!shouldSucceed) ++wrongOutcomes;
            claimedIndexes.push(index);
            claimantOf[index] = actor;
            claimedAtOf[index] = uint64(now_);
            ++claimsInWindow;
        } catch {
            if (shouldSucceed) ++wrongOutcomes;
        }
    }

    function sweep(bool asOwner) external {
        vm.warp(now_);
        uint256 balance = address(DROP).balance;
        vm.prank(asOwner ? OWNER : address(0xBEEF));
        try DROP.sweepAfterExpiry(RECIPIENT) {
            swept += balance;
            if (now_ < EXPIRES_AT) ++sweepsBeforeExpiry;
            if (!asOwner) ++sweepsByStrangers;
        } catch {
            if (asOwner && now_ >= EXPIRES_AT) ++wrongOutcomes;
        }
    }
}

contract TimeLockMerkleDropH22InvariantTest is DropFixture {
    TimeLockMerkleDropH22 internal drop;
    DropHandler internal handler;

    function setUp() public {
        drop = new TimeLockMerkleDropH22();
        uint256 start = UNLOCK_AT - 4 hours;
        vm.warp(start);
        handler = new DropHandler(drop, start);
        targetContract(address(handler));
        bytes4[] memory actions = new bytes4[](4);
        actions[0] = DropHandler.step.selector;
        actions[1] = DropHandler.fund.selector;
        actions[2] = DropHandler.claim.selector;
        actions[3] = DropHandler.sweep.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// @notice The handler's own success paths work, so the invariants below are not vacuous.
    function test_handlerReachesClaimsAndSweeps() public {
        handler.fund(2 ether);
        handler.claim(1, 1, false); // too early
        handler.sweep(true); // too early
        assertEq(handler.claimsInWindow(), 0);
        assertEq(handler.swept(), 0);

        handler.step(4 hours); // now at UNLOCK_AT
        handler.claim(1, 1, false);
        handler.claim(1, 2, false); // duplicate
        handler.claim(2, 2, true); // bad leaf
        handler.sweep(true); // still too early
        handler.sweep(false);
        assertEq(handler.claimsInWindow(), 1);
        assertEq(handler.swept(), 0);

        for (uint256 i; i < 4; ++i) {
            handler.step(6 hours);
        }
        assertEq(handler.now_(), EXPIRES_AT);
        handler.claim(3, 3, false); // too late
        handler.sweep(false);
        assertEq(handler.swept(), 0);
        handler.sweep(true);
        assertEq(handler.swept(), 2 ether);
        assertEq(handler.claimsInWindow(), 1);

        invariant_ethIsConserved();
        invariant_outcomesFollowTheRules();
        invariant_claimRecordsAreWriteOnce();
    }

    /// @notice ETH only ever leaves through an owner sweep after expiry, and all of it is accounted for.
    function invariant_ethIsConserved() public view {
        assertEq(address(drop).balance + handler.swept(), handler.funded());
        assertEq(handler.RECIPIENT().balance, handler.swept());
        assertEq(handler.sweepsBeforeExpiry(), 0);
        assertEq(handler.sweepsByStrangers(), 0);
        if (handler.now_() < EXPIRES_AT) assertEq(address(drop).balance, handler.funded());
    }

    /// @notice Every call ended the way the clock, the bitmap and the proof said it should.
    function invariant_outcomesFollowTheRules() public view {
        assertEq(handler.wrongOutcomes(), 0);
    }

    /// @notice A claim, once recorded, never changes, and only happens inside the window.
    function invariant_claimRecordsAreWriteOnce() public view {
        uint256 count = handler.claimedCount();
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexes(i);
            assertTrue(drop.isClaimed(index));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, handler.claimantOf(index));
            assertEq(claimedAt, handler.claimedAtOf(index));
            assertEq(leaf, ROOT);
            assertTrue(claimedAt >= UNLOCK_AT && claimedAt < EXPIRES_AT);
        }
        assertEq(drop.totalSupply(), 0);
    }
}
