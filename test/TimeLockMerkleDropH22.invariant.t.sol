// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Drives the vault through random claims, deposits, sweeps and time steps, and keeps its own books.
contract DropHandler is DropFixture {
    TimeLockMerkleDropH22 public immutable DROP;
    bytes32 internal immutable TREE_ROOT;
    address payable public immutable RECIPIENT;

    bytes32[] internal _tree;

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
    mapping(uint256 index => bytes32 leaf) public leafOf;
    mapping(bytes32 leaf => uint256 times) public timesRecorded;

    constructor(TimeLockMerkleDropH22 drop, bytes32[] memory tree, uint256 start) {
        DROP = drop;
        TREE_ROOT = drop.MERKLE_ROOT();
        RECIPIENT = payable(makeAddr("sweep recipient"));
        _tree = tree;
        now_ = start;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndexes.length;
    }

    function treeSize() external view returns (uint256) {
        return _tree.length;
    }

    function treeLeaf(uint256 position) external view returns (bytes32) {
        return _tree[position];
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

    /// @param mode 0 and 1: a real leaf with its proof. 2: that proof with a leaf that is not in the tree.
    /// 3: the root itself with an empty proof.
    function claim(uint256 index, uint256 leafSeed, uint256 actorSeed, uint256 mode) external {
        vm.warp(now_);
        index = bound(index, 0, 600);
        mode = bound(mode, 0, 3);
        uint256 position = bound(leafSeed, 0, _tree.length - 1);
        address actor = address(uint160(bound(actorSeed, 1, 20) + 0xC1A100));

        bytes32[] memory tree = _tree;
        bytes32 leaf = tree[position];
        bytes32[] memory proof = _treeProof(tree, position);
        if (mode == 2) leaf = bytes32(uint256(leaf) ^ 1);
        if (mode == 3) (leaf, proof) = (TREE_ROOT, new bytes32[](0));

        bool open = now_ >= UNLOCK_AT && now_ < EXPIRES_AT;
        bool shouldSucceed = open && !DROP.isClaimed(index) && timesRecorded[leaf] == 0 && mode < 2;

        vm.prank(actor);
        try DROP.claim(index, leaf, proof) {
            if (!shouldSucceed) ++wrongOutcomes;
            claimedIndexes.push(index);
            claimantOf[index] = actor;
            claimedAtOf[index] = uint64(now_);
            leafOf[index] = leaf;
            ++timesRecorded[leaf];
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

/// @notice Runs on the shipped runtime bytecode with only the root swapped for a tree built here: nothing
/// can be claimed from the production root without its leaves, which are not in this repository.
contract TimeLockMerkleDropH22InvariantTest is DropFixture {
    uint256 internal constant LEAF_COUNT = 24;

    TimeLockMerkleDropH22 internal drop;
    DropHandler internal handler;

    function setUp() public {
        bytes32[] memory tree = _leaves(LEAF_COUNT);
        drop = _cloneWithRoot(_treeRoot(tree), "drop with test root");
        uint256 start = UNLOCK_AT - 4 hours;
        vm.warp(start);
        handler = new DropHandler(drop, tree, start);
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
        handler.claim(1, 0, 1, 0); // too early
        handler.sweep(true); // too early
        assertEq(handler.claimsInWindow(), 0);
        assertEq(handler.swept(), 0);

        handler.step(4 hours); // now at UNLOCK_AT
        handler.claim(1, 0, 1, 0);
        handler.claim(1, 1, 2, 0); // duplicate index
        handler.claim(2, 0, 2, 0); // spent leaf
        handler.claim(2, 1, 2, 2); // bad leaf
        handler.claim(2, 1, 2, 3); // the root with no proof
        handler.sweep(true); // still too early
        handler.sweep(false);
        assertEq(handler.claimsInWindow(), 1);
        assertEq(handler.swept(), 0);
        handler.claim(2, 1, 2, 1);
        assertEq(handler.claimsInWindow(), 2);

        for (uint256 i; i < 4; ++i) {
            handler.step(6 hours);
        }
        assertEq(handler.now_(), EXPIRES_AT);
        handler.claim(3, 3, 3, 0); // too late
        handler.sweep(false);
        assertEq(handler.swept(), 0);
        handler.sweep(true);
        assertEq(handler.swept(), 2 ether);
        assertEq(handler.claimsInWindow(), 2);
        assertEq(handler.wrongOutcomes(), 0);

        invariant_ethIsConserved();
        invariant_outcomesFollowTheRules();
        invariant_claimRecordsAreWriteOnce();
        invariant_everyLeafIsRecordedAtMostOnce();
    }

    /// @notice ETH only ever leaves through an owner sweep after expiry, and all of it is accounted for.
    function invariant_ethIsConserved() public view {
        assertEq(address(drop).balance + handler.swept(), handler.funded());
        assertEq(handler.RECIPIENT().balance, handler.swept());
        assertEq(handler.sweepsBeforeExpiry(), 0);
        assertEq(handler.sweepsByStrangers(), 0);
        if (handler.now_() < EXPIRES_AT) assertEq(address(drop).balance, handler.funded());
    }

    /// @notice Every call ended the way the clock, the bitmap, the spent leaves and the proof said it should.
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
            assertEq(leaf, handler.leafOf(index));
            assertTrue(claimedAt >= UNLOCK_AT && claimedAt < EXPIRES_AT);
        }
        assertEq(drop.totalSupply(), 0);
    }

    /// @notice There are never more records than leaves, no leaf is recorded twice, and the root is never one.
    function invariant_everyLeafIsRecordedAtMostOnce() public view {
        uint256 size = handler.treeSize();
        assertLe(handler.claimedCount(), size);
        uint256 spent;
        for (uint256 i; i < size; ++i) {
            bytes32 leaf = handler.treeLeaf(i);
            uint256 times = handler.timesRecorded(leaf);
            assertLe(times, 1);
            assertEq(drop.isLeafClaimed(leaf), times == 1);
            spent += times;
        }
        assertEq(spent, handler.claimedCount());
        assertFalse(drop.isLeafClaimed(drop.MERKLE_ROOT()));
    }
}
