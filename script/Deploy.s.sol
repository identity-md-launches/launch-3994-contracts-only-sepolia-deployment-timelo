// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH22} from "../src/TimeLockMerkleDropH22.sol";

/// @notice Reference deployment for review and local rehearsal. The launch itself deploys the contract
/// from its built bytecode; this script is not part of that and reads no environment.
/// There is nothing to configure: no constructor arguments, no post-deployment calls.
contract Deploy is Script {
    function run() external returns (TimeLockMerkleDropH22 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }

    /// @notice Deploys the vault. Whoever calls this gets no rights over it: the owner is a constant.
    function deploy() public returns (TimeLockMerkleDropH22 drop) {
        drop = new TimeLockMerkleDropH22();
    }
}
