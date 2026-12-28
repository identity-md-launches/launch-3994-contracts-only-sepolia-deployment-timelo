// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Deploy} from "../script/Deploy.s.sol";
import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";
import {DropFixture} from "./utils/DropFixture.sol";

contract DeployTest is DropFixture {
    function test_deployNeedsNoConfigurationAndGrantsTheDeployerNothing() public {
        Deploy script = new Deploy();
        TimeLockMerkleDropH22 drop = script.deploy();

        assertGt(address(drop).code.length, 0);
        assertLe(address(drop).code.length, 24_576);
        assertEq(drop.DROP_HOUR(), DROP_HOUR);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.owner(), OWNER);
        assertTrue(drop.owner() != address(script) && drop.owner() != address(this) && drop.owner() != tx.origin);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH22.NotOwner.selector);
        vm.prank(address(script));
        drop.sweepAfterExpiry(payable(address(this)));
    }

    function testFuzz_deployAtAnyTime(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH22 drop = new Deploy().deploy();
        assertEq(drop.symbol(), "TLMD22");
    }

    /// @dev The launch deploys the creation code as built, with nothing appended.
    function test_creationCodeTakesNoArguments() public {
        bytes memory code = type(TimeLockMerkleDropH22).creationCode;
        address created;
        assembly ("memory-safe") {
            created := create2(0, add(code, 32), mload(code), 0x22)
        }
        assertTrue(created != address(0));
        assertEq(TimeLockMerkleDropH22(payable(created)).owner(), OWNER);
    }
}
