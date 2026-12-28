// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH22} from "../../src/TimeLockMerkleDropH22.sol";
import {H22Harness} from "./H22Harness.sol";
import {WalletGas} from "./WalletGas.sol";

/// @dev Code for the owner's address: an owner that is a contract and passes calls on for anybody.
contract OpenOwner {
    function sweepFor(TimeLockMerkleDropH22 drop, address payable to) external {
        drop.sweepAfterExpiry(to);
    }
}

/// @dev Reenters through the owner contract while being paid, and keeps what the second sweep answered.
contract ReentrantPayee {
    OpenOwner private immutable _owner;
    bytes public answer;
    uint256 public payments;

    constructor(OpenOwner owner_) {
        _owner = owner_;
    }

    receive() external payable {
        ++payments;
        try _owner.sweepFor(TimeLockMerkleDropH22(payable(msg.sender)), payable(address(this))) {}
        catch (bytes memory reason) {
            answer = reason;
        }
    }
}

/// @dev Sends part of what it is paid straight back.
contract RefundingPayee {
    receive() external payable {
        (bool ok,) = msg.sender.call{value: msg.value / 4}("");
        require(ok);
    }
}

/// @dev A payee with real work to do, so the payment needs far more than a stipend.
contract BookkeepingPayee {
    uint256[] public received;

    event Booked(uint256 amount);

    receive() external payable {
        for (uint256 i; i < 5; ++i) {
            received.push(msg.value + i);
        }
        emit Booked(msg.value);
    }
}

contract NoEtherPayee {
    error Closed();

    receive() external payable {
        revert Closed();
    }
}

/// @notice `sweepAfterExpiry` and the ways ETH can arrive, on the contract exactly as it ships.
contract H22SweepTest is H22Harness, WalletGas {
    address payable internal payee = payable(makeAddr("payee"));

    function setUp() public {
        vm.warp(UNLOCK - 30 days);
        _setUpVaults();
        vm.deal(address(shipped), 4 ether);
    }

    function test_ownerIsHeldUntilTheSecondOfExpiry() public {
        uint256[6] memory early = [uint256(0), 1, UNLOCK - 1, UNLOCK, UNLOCK + 12 hours, EXPIRY - 1];
        for (uint256 i; i < early.length; ++i) {
            vm.warp(early[i]);
            vm.expectRevert(TimeLockMerkleDropH22.NotYetExpired.selector);
            vm.prank(LAUNCH_OWNER);
            shipped.sweepAfterExpiry(payee);
        }
        assertEq(address(shipped).balance, 4 ether);

        vm.warp(EXPIRY);
        vm.prank(LAUNCH_OWNER);
        shipped.sweepAfterExpiry(payee);
        assertEq(payee.balance, 4 ether);
        assertEq(address(shipped).balance, 0);
    }

    /// @dev Including the deployer, the vault itself, the zero address and an origin that is the owner.
    function testFuzz_onlyTheOwnerSweeps(address caller, uint256 timestamp, address payable to) public {
        vm.assume(caller != LAUNCH_OWNER);
        address[4] memory callers = [caller, address(this), address(shipped), address(0)];
        for (uint256 i; i < callers.length; ++i) {
            vm.warp(i == 0 ? timestamp : bound(timestamp, EXPIRY, type(uint256).max));
            vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
            vm.prank(callers[i], LAUNCH_OWNER);
            shipped.sweepAfterExpiry(to);
        }
        assertEq(address(shipped).balance, 4 ether);
    }

    function test_refusedRecipientsKeepTheBalance() public {
        vm.warp(EXPIRY);
        address payable closed = payable(address(new NoEtherPayee()));
        vm.startPrank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH22.ZeroRecipient.selector);
        shipped.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH22.SelfRecipient.selector);
        shipped.sweepAfterExpiry(payable(address(shipped)));
        vm.expectRevert(TimeLockMerkleDropH22.SweepFailed.selector);
        shipped.sweepAfterExpiry(closed);
        assertEq(address(shipped).balance, 4 ether);
        // a failed sweep does not leave the guard shut
        shipped.sweepAfterExpiry(payee);
        vm.stopPrank();
        assertEq(payee.balance, 4 ether);
    }

    function test_sweepIsNotPayable() public {
        vm.warp(EXPIRY);
        vm.deal(LAUNCH_OWNER, 1 ether);
        bytes memory data = abi.encodeCall(shipped.sweepAfterExpiry, (payee));
        vm.prank(LAUNCH_OWNER);
        (bool ok,) = address(shipped).call{value: 1}(data);
        assertFalse(ok);
    }

    /// @dev The payee gets a second sweep in through the owner itself, so only the guard stands in the way.
    function test_reentryThroughTheOwnerIsStoppedByTheGuard() public {
        vm.etch(LAUNCH_OWNER, type(OpenOwner).runtimeCode);
        ReentrantPayee thief = new ReentrantPayee(OpenOwner(LAUNCH_OWNER));
        vm.warp(EXPIRY);
        OpenOwner(LAUNCH_OWNER).sweepFor(shipped, payable(address(thief)));
        assertEq(thief.payments(), 1);
        assertEq(thief.answer(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        assertEq(address(thief).balance, 4 ether);
    }

    function test_etherSentBackDuringASweepIsNotLost() public {
        vm.warp(EXPIRY);
        address payable refunder = payable(address(new RefundingPayee()));
        vm.startPrank(LAUNCH_OWNER);
        shipped.sweepAfterExpiry(refunder);
        assertEq(refunder.balance, 3 ether);
        assertEq(address(shipped).balance, 1 ether);
        shipped.sweepAfterExpiry(payee);
        vm.stopPrank();
        assertEq(payee.balance, 1 ether);
    }

    function testFuzz_wholeBalanceMovesAndClaimsStay(uint128 deposited, uint128 forced, uint256 timestamp) public {
        vm.warp(UNLOCK);
        vault.claim(9, _leafFor(9), _proof(9));

        vm.deal(address(this), deposited);
        vm.expectEmit(address(vault));
        emit TimeLockMerkleDropH22.EthReceived(address(this), deposited);
        (bool ok,) = address(vault).call{value: deposited}("");
        assertTrue(ok);
        uint256 total = uint256(deposited) + forced;
        vm.deal(address(vault), total); // ETH that arrives without `receive`, as from a block reward

        vm.warp(bound(timestamp, EXPIRY, type(uint256).max));
        vm.expectEmit(address(vault));
        emit TimeLockMerkleDropH22.SweptAfterExpiry(payee, total);
        vm.prank(LAUNCH_OWNER);
        vault.sweepAfterExpiry(payee);
        assertEq(payee.balance, total);
        assertEq(address(vault).balance, 0);
        assertTrue(vault.isClaimed(9));
        _assertRecord(vault, 9, address(this), _leafFor(9), UNLOCK);
    }

    function test_etherWithCalldataIsRefused() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(shipped).call{value: 1 ether}(hex"01");
        assertFalse(ok, "there is no payable fallback");
        assertEq(address(shipped).balance, 4 ether);
    }

    // ------------------------------------------------------------ a wallet's gas

    /// @dev `sweepAfterExpiry` looks at the result of its call instead of letting it bubble. Short of gas it
    /// must revert, never report a sweep that did not happen.
    function test_walletGas_sweep() public {
        vm.warp(EXPIRY);
        address payable books = payable(address(new BookkeepingPayee()));
        assertSameAtWalletGas(LAUNCH_OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (payee)));
        assertSameAtWalletGas(LAUNCH_OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (books)));
    }

    /// @dev At any gas at all: either it reverts and nothing moved, or everything moved.
    function testFuzz_sweepIsAllOrNothingAtAnyGas(uint256 gas_) public {
        vm.warp(EXPIRY);
        address payable books = payable(address(new BookkeepingPayee()));
        gas_ = bound(gas_, 1_000, 300_000);
        bytes memory data = abi.encodeCall(shipped.sweepAfterExpiry, (books));
        vm.prank(LAUNCH_OWNER);
        (bool ok,) = address(shipped).call{gas: gas_}(data);
        assertEq(books.balance, ok ? 4 ether : 0);
        assertEq(address(shipped).balance, ok ? 0 : 4 ether);
        if (ok) assertEq(BookkeepingPayee(books).received(4), 4 ether + 4);
    }

    function test_walletGas_claimAndDeposit() public {
        vm.warp(UNLOCK);
        assertSameAtWalletGas(_holder(2), address(vault), abi.encodeCall(vault.claim, (2, _leafFor(2), _proof(2))));
        vm.deal(_holder(2), 1 ether);
        assertSameAtWalletGas(_holder(2), address(vault), 1 ether, "");
    }
}
