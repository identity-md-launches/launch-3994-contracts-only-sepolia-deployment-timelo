// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {TimeLockMerkleDropH22} from "../../src/TimeLockMerkleDropH22.sol";
import {H22Harness, HeapTree} from "./H22Harness.sol";

/// @notice Deployment, the external interface as the brief spells it, and every way into and out of `claim`.
contract H22ClaimTest is H22Harness {
    function setUp() public {
        vm.warp(UNLOCK - 30 days);
        _setUpVaults();
    }

    // ------------------------------------------------------------ deployment and interface

    function test_datesInTheBriefAreTheTimestampsInTheContract() public view {
        uint256 newYear2026 = 1_767_225_600; // 2026-01-01T00:00:00Z
        assertEq(shipped.UNLOCK_AT(), newYear2026 + 364 days + 15 hours, "2026-12-31T15:00:00Z");
        assertEq(shipped.EXPIRES_AT(), newYear2026 + 365 days + 15 hours, "2027-01-01T15:00:00Z");
        assertEq(shipped.EXPIRES_AT() - shipped.UNLOCK_AT(), 86_400);
        assertEq(shipped.DROP_HOUR(), 22);
        assertEq(shipped.MERKLE_ROOT(), PRODUCTION_ROOT);
        assertEq(shipped.owner(), LAUNCH_OWNER);
    }

    function testFuzz_constructorNeverRevertsOnTheClock(uint256 timestamp, address deployer) public {
        vm.warp(timestamp);
        vm.prank(deployer);
        TimeLockMerkleDropH22 fresh = new TimeLockMerkleDropH22();
        assertEq(address(fresh).codehash, address(shipped).codehash, "same code whenever and by whomever");
        assertEq(fresh.owner(), LAUNCH_OWNER, "the deployer is not the owner");
        assertEq(address(fresh).balance, 0);
    }

    function test_constructorAtTheEdgesOfTime() public {
        uint256[7] memory times = [uint256(0), 1, UNLOCK - 1, UNLOCK, EXPIRY, type(uint64).max, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(new TimeLockMerkleDropH22().totalSupply(), 0);
        }
    }

    /// @dev Raw calls by the signatures in the brief: a renamed function or a changed type fails here.
    function test_viewsAnswerToTheBriefsSignatures() public view {
        assertEq(_view("symbol()"), abi.encode("TLMD22"));
        assertEq(_view("totalSupply()"), abi.encode(uint256(0)));
        assertEq(_view("isWindowOpen()"), abi.encode(false));
        assertEq(_view("DROP_HOUR()"), abi.encode(uint256(22)));
        (bool ok, bytes memory out) =
            address(shipped).staticcall(abi.encodeWithSignature("isClaimed(uint256)", type(uint256).max));
        assertTrue(ok);
        assertEq(out, abi.encode(false));
        (ok, out) = address(shipped).staticcall(abi.encodeWithSignature("claimRecord(uint256)", 0));
        assertTrue(ok);
        assertEq(out, abi.encode(address(0), bytes32(0), uint64(0)));
        (ok, out) = address(shipped)
            .staticcall(abi.encodeWithSignature("verifyLeaf(bytes32,bytes32[])", bytes32("x"), new bytes32[](3)));
        assertTrue(ok);
        assertEq(out, abi.encode(false));
    }

    function _view(string memory signature) private view returns (bytes memory out) {
        bool ok;
        (ok, out) = address(shipped).staticcall(abi.encodeWithSignature(signature));
        assertTrue(ok, signature);
    }

    /// @dev Not a token, not pausable, not upgradeable, no other admin entry. Tried as the owner, during the
    /// window and after it, on the raw selectors.
    function test_thereIsNoOtherAdminOrTokenEntryPoint() public {
        bytes[] memory calls = new bytes[](16);
        calls[0] = abi.encodeWithSignature("pause()");
        calls[1] = abi.encodeWithSignature("unpause()");
        calls[2] = abi.encodeWithSignature("transferOwnership(address)", address(this));
        calls[3] = abi.encodeWithSignature("renounceOwnership()");
        calls[4] = abi.encodeWithSignature("upgradeTo(address)", address(this));
        calls[5] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(this), "");
        calls[6] = abi.encodeWithSignature("initialize()");
        calls[7] = abi.encodeWithSignature("initialize(address)", address(this));
        calls[8] = abi.encodeWithSignature("mint(address,uint256)", address(this), 1);
        calls[9] = abi.encodeWithSignature("transfer(address,uint256)", address(this), 0);
        calls[10] = abi.encodeWithSignature("approve(address,uint256)", address(this), 1);
        calls[11] = abi.encodeWithSignature("balanceOf(address)", address(this));
        calls[12] = abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0));
        calls[13] = abi.encodeWithSignature("sweep(address)", address(this));
        calls[14] = abi.encodeWithSignature("withdraw()");
        calls[15] = hex"deadbeef";
        uint256[2] memory times = [UNLOCK, EXPIRY];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(LAUNCH_OWNER);
                (bool ok,) = address(shipped).call(calls[i]);
                assertFalse(ok, string.concat("entry point ", vm.toString(i)));
            }
        }
    }

    function testFuzz_windowIsHalfOpen(uint256 timestamp) public {
        vm.warp(timestamp);
        // days counted from 15:00 UTC: the window is exactly one of them
        bool inside = timestamp >= 15 hours && (timestamp - 15 hours) / 1 days == UNLOCK / 1 days;
        assertEq(shipped.isWindowOpen(), inside);
        uint256 near = bound(timestamp, UNLOCK - 3, EXPIRY + 3);
        vm.warp(near);
        assertEq(shipped.isWindowOpen(), near >= UNLOCK && near < EXPIRY);
    }

    function test_windowEdges() public {
        vm.warp(UNLOCK - 1);
        assertFalse(shipped.isWindowOpen());
        vm.warp(UNLOCK);
        assertTrue(shipped.isWindowOpen());
        vm.warp(EXPIRY - 1);
        assertTrue(shipped.isWindowOpen());
        vm.warp(EXPIRY);
        assertFalse(shipped.isWindowOpen());
    }

    // ------------------------------------------------------------ the clock

    /// @dev One participant, one valid call, walked across all four edges. The refusals leave no trace, so
    /// the same call works as soon as the window opens.
    function test_oneValidClaimAcrossEveryEdge() public {
        bytes32 leaf = _leafFor(3);
        bytes32[] memory proof = _proof(3);

        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        vm.prank(_holder(3));
        vault.claim(3, leaf, proof);
        _assertUntouched(vault, 3, leaf);

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vm.prank(_holder(3));
        vault.claim(3, leaf, proof);
        _assertUntouched(vault, 3, leaf);

        uint256 closed = vm.snapshotState();
        uint256[2] memory valid = [UNLOCK, EXPIRY - 1];
        for (uint256 i; i < valid.length; ++i) {
            vm.warp(valid[i]);
            vm.prank(_holder(3));
            vault.claim(3, leaf, proof);
            assertTrue(vault.isClaimed(3));
            assertTrue(vault.isLeafClaimed(leaf));
            _assertRecord(vault, 3, _holder(3), leaf, valid[i]);
            vm.revertToState(closed);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_validClaimFollowsTheClockOnly(uint256 timestamp, bool anywhere, uint256 who, uint256 index)
        public
    {
        if (!anywhere) timestamp = bound(timestamp, UNLOCK - 2 days, EXPIRY + 2 days);
        who = bound(who, 0, LEAVES - 1);
        vm.warp(timestamp);
        bytes32[] memory proof = _proof(who);
        bool succeeds = timestamp >= UNLOCK && timestamp < EXPIRY;
        if (timestamp < UNLOCK) vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        else if (!succeeds) vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vm.prank(_holder(who));
        vault.claim(index, _leafFor(who), proof);
        if (succeeds) _assertRecord(vault, index, _holder(who), _leafFor(who), timestamp);
        else _assertUntouched(vault, index, _leafFor(who));
    }

    /// @dev A clock whose low 64 bits fall inside the window is still long past it.
    function test_clockIsNotTruncatedTo64Bits() public {
        vm.warp((uint256(1) << 64) + UNLOCK + 1);
        assertFalse(vault.isWindowOpen());
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vault.claim(0, _leafFor(0), proof);
    }

    // ------------------------------------------------------------ which error, when several apply

    function test_clockIsCheckedBeforeDuplicateAndProof() public {
        vm.warp(UNLOCK);
        bytes32[] memory proof = _proof(1);
        vault.claim(1, _leafFor(1), proof);

        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vault.claim(1, _leafFor(1), proof);
        vm.expectRevert(TimeLockMerkleDropH22.DropExpired.selector);
        vault.claim(1, bytes32(0), new bytes32[](0));
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH22.NotYetUnlocked.selector);
        vault.claim(1, bytes32(0), new bytes32[](0));
    }

    function test_duplicateIsCheckedBeforeProof() public {
        vm.warp(UNLOCK);
        bytes32[] memory proof = _proof(1);
        vault.claim(1, _leafFor(1), proof);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vault.claim(1, keccak256("junk"), proof);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vault.claim(2, keccak256("junk"), proof);
    }

    // ------------------------------------------------------------ duplicates

    /// @dev The first record survives every later attempt on the index: same caller, another caller, another
    /// genuine leaf, another second.
    function testFuzz_firstClaimOnAnIndexIsFinal(uint256 index, uint256 a, uint256 b, uint256 later) public {
        a = bound(a, 0, LEAVES - 1);
        b = (a + bound(b, 1, LEAVES - 1)) % LEAVES;
        later = bound(later, UNLOCK, EXPIRY - 1);
        bytes32[] memory proofA = _proof(a);
        bytes32[] memory proofB = _proof(b);

        vm.warp(UNLOCK);
        vm.prank(_holder(a));
        vault.claim(index, _leafFor(a), proofA);

        vm.warp(later);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(_holder(a));
        vault.claim(index, _leafFor(a), proofA);
        vm.expectRevert(TimeLockMerkleDropH22.AlreadyClaimed.selector);
        vm.prank(_holder(b));
        vault.claim(index, _leafFor(b), proofB);

        _assertRecord(vault, index, _holder(a), _leafFor(a), UNLOCK);
        assertFalse(vault.isLeafClaimed(_leafFor(b)), "the refused leaf is not spent");

        // and the refused participant can still claim elsewhere
        unchecked {
            ++index;
        }
        vm.prank(_holder(b));
        vault.claim(index, _leafFor(b), proofB);
        _assertRecord(vault, index, _holder(b), _leafFor(b), later);
    }

    function testFuzz_aClaimTouchesNoOtherIndex(uint256 index, uint256 other) public {
        vm.warp(UNLOCK);
        vault.claim(index, _leafFor(0), _proof(0));
        assertTrue(vault.isClaimed(index));
        if (other != index) assertFalse(vault.isClaimed(other));
        for (uint256 bit; bit < 256; ++bit) {
            uint256 neighbour = index ^ (uint256(1) << bit); // differs in one bit, in the word or in the offset
            assertFalse(vault.isClaimed(neighbour));
        }
    }

    function test_indexesAtTheEdgesOfWords() public {
        vm.warp(UNLOCK);
        uint256 top = type(uint256).max;
        uint256[8] memory indexes = [uint256(0), 1, 255, 256, 511, 512, top - 255, top];
        for (uint256 i; i < indexes.length; ++i) {
            assertFalse(vault.isClaimed(indexes[i]));
            vault.claim(indexes[i], _leafFor(i), _proof(i));
        }
        for (uint256 i; i < indexes.length; ++i) {
            _assertRecord(vault, indexes[i], address(this), _leafFor(i), UNLOCK);
        }
        assertFalse(vault.isClaimed(254));
        assertFalse(vault.isClaimed(257));
        assertFalse(vault.isClaimed(top - 1));
        assertFalse(vault.isClaimed(top - 256));
    }

    /// @dev "Packed bitmap", without knowing the layout: claims in one 256-index word write one storage slot
    /// in common that claims in different words do not.
    function test_bitmapPacks256IndexesToAWord() public {
        vm.warp(UNLOCK);
        bytes32[] memory first = _writesOfClaim(1, 0);
        bytes32[] memory sameWord = _writesOfClaim(255, 1);
        bytes32[] memory nextWord = _writesOfClaim(256, 2);
        assertEq(_common(first, sameWord), _common(first, nextWord) + 1);
    }

    function _writesOfClaim(uint256 index, uint256 who) private returns (bytes32[] memory writes) {
        bytes32[] memory proof = _proof(who);
        vm.record();
        vault.claim(index, _leafFor(who), proof);
        (, writes) = vm.accesses(address(vault));
    }

    function _common(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 n) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) ++n;
            }
        }
    }

    // ------------------------------------------------------------ proofs

    function test_forgedProofsAreRefusedAndLeaveNoTrace() public {
        vm.warp(UNLOCK);
        bytes32 leaf = _leafFor(5);
        bytes32[] memory proof = _proof(5);
        uint256 depth = proof.length;

        for (uint256 i; i < depth; ++i) {
            bytes32[] memory altered = _proof(5);
            altered[i] = ~altered[i];
            _refused(5, leaf, altered);
        }
        bytes32[] memory swapped = _proof(5);
        (swapped[0], swapped[1]) = (swapped[1], swapped[0]);
        _refused(5, leaf, swapped);

        bytes32[] memory padded = new bytes32[](depth + 1);
        for (uint256 i; i < depth; ++i) {
            padded[i] = proof[i];
        }
        _refused(5, leaf, padded);

        bytes32[] memory shortened = new bytes32[](depth - 1);
        for (uint256 i; i < depth - 1; ++i) {
            shortened[i] = proof[i];
        }
        _refused(5, leaf, shortened);

        _refused(5, leaf, _proof(6)); // somebody else's proof
        _refused(5, leaf, new bytes32[](0));
        _refused(5, bytes32(0), new bytes32[](0));
        _refused(5, bytes32(0), proof);
        _refused(5, nodes[0], proof); // the root in place of the leaf
        _refused(5, leaf, new bytes32[](1024)); // far deeper than any tree
        _assertUntouched(vault, 5, leaf);

        vm.prank(_holder(5));
        vault.claim(5, leaf, proof);
        _assertRecord(vault, 5, _holder(5), leaf, UNLOCK);
    }

    function _refused(uint256 index, bytes32 leaf, bytes32[] memory proof) private {
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        vault.claim(index, leaf, proof);
    }

    /// @dev Everything in the window that is public knowledge: the production root, zero, and random values.
    function testFuzz_nothingClaimsAgainstTheProductionRoot(
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof,
        uint256 at
    ) public {
        vm.warp(bound(at, UNLOCK, EXPIRY - 1));
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        shipped.claim(index, leaf, proof);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        shipped.claim(index, PRODUCTION_ROOT, new bytes32[](0));
        assertFalse(shipped.isClaimed(index));
    }

    function testFuzz_treesOfEverySize(uint256 size, uint256 who, uint256 index) public {
        size = bound(size, 2, 70);
        who = bound(who, 0, size - 1);
        bytes32[] memory leaves = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            leaves[i] = _leafFor(i);
        }
        bytes32[] memory tree = HeapTree.build(leaves);
        TimeLockMerkleDropH22 drop = _deployWithRoot(tree[0]);
        bytes32[] memory proof = HeapTree.proofOf(tree, who);
        assertTrue(drop.verifyLeaf(leaves[who], proof));
        assertFalse(drop.verifyLeaf(_leafFor(size), proof), "an outsider's leaf");
        assertFalse(shipped.verifyLeaf(leaves[who], proof), "a leaf of another tree");

        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH22.InvalidProof.selector);
        drop.claim(index, _leafFor(size), proof);
        drop.claim(index, leaves[who], proof);
        _assertRecord(drop, index, address(this), leaves[who], UNLOCK);
    }

    function test_malformedCalldataReverts() public {
        vm.warp(UNLOCK);
        bytes memory good = abi.encodeCall(vault.claim, (4, _leafFor(4), _proof(4)));
        bytes memory cut = new bytes(good.length - 1);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = good[i];
        }
        (bool ok,) = address(vault).call(cut);
        assertFalse(ok, "truncated proof array");
        (ok,) = address(vault).call(abi.encodePacked(vault.claim.selector));
        assertFalse(ok, "no arguments");
        _assertUntouched(vault, 4, _leafFor(4));
        (ok,) = address(vault).call(good);
        assertTrue(ok, "the untouched calldata is good");
    }

    // ------------------------------------------------------------ the event, and no money in or out

    function test_eventIsExactlyAsTheBriefDeclaresIt() public {
        vm.warp(EXPIRY - 1);
        bytes32[] memory proof = _proof(7);
        vm.recordLogs();
        vm.prank(_holder(7));
        vault.claim(777, _leafFor(7), proof);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(vault));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 22);
        assertEq(uint256(logs[0].topics[2]), 777);
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(_holder(7)))));
        assertEq(logs[0].data, abi.encode(_leafFor(7), uint64(EXPIRY - 1)));
    }

    function test_claimTakesAndPaysNoEther() public {
        vm.warp(UNLOCK);
        vm.deal(address(vault), 3 ether);
        vm.deal(address(this), 1 ether);
        bytes memory data = abi.encodeCall(vault.claim, (4, _leafFor(4), _proof(4)));
        (bool ok,) = address(vault).call{value: 1}(data);
        assertFalse(ok, "claim is not payable");
        _assertUntouched(vault, 4, _leafFor(4));

        (ok,) = address(vault).call(data);
        assertTrue(ok);
        assertEq(address(vault).balance, 3 ether, "a claim pays nothing out");
        assertEq(address(this).balance, 1 ether);
        assertEq(vault.totalSupply(), 0);
    }
}
