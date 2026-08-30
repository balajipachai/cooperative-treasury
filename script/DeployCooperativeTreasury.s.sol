// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {CooperativeTreasury} from "../src/CooperativeTreasury.sol";

/// @notice Deploys CooperativeTreasury using configuration read entirely from
///         environment variables — no address or share value is hardcoded here.
///
/// The deployer key itself is never read from an env var: it comes from Foundry's
/// encrypted keystore via `cast wallet import`, and the deployment is broadcast with
/// `forge script ... --account <name> --sender <address>` (see README for the full
/// command). vm.startBroadcast() with no argument picks up that account automatically.
///
/// Required env vars (see .env.example):
///   COOP_ADMIN_ADDRESS   - receives DEFAULT_ADMIN_ROLE + COOPERATIVE_ADMIN_ROLE
///   PROTOCOL_ADDRESS     - receives rounding remainders and zero-member deposits
///   INITIAL_MEMBERS      - comma-separated addresses, e.g. "0xabc...,0xdef..." (may be empty)
///   INITIAL_SHARES       - comma-separated basis-point shares, parallel to INITIAL_MEMBERS
contract DeployCooperativeTreasury is Script {
    function run() external returns (CooperativeTreasury treasury) {
        address coopAdmin = vm.envAddress("COOP_ADMIN_ADDRESS");
        address protocolAddress = vm.envAddress("PROTOCOL_ADDRESS");

        address[] memory initialMembers = _readAddressArray("INITIAL_MEMBERS");
        uint256[] memory initialShares = _readUintArray("INITIAL_SHARES");
        require(initialMembers.length == initialShares.length, "INITIAL_MEMBERS/INITIAL_SHARES length mismatch");

        vm.startBroadcast();
        treasury = new CooperativeTreasury(coopAdmin, protocolAddress, initialMembers, initialShares);
        vm.stopBroadcast();

        console2.log("CooperativeTreasury deployed at:", address(treasury));
        console2.log("Coop admin:", coopAdmin);
        console2.log("Protocol address:", protocolAddress);
        console2.log("Initial members registered:", initialMembers.length);
    }

    /// @dev Returns an empty array if the env var is unset, rather than reverting, so a
    ///      treasury can be deployed with zero initial members and populated afterward.
    function _readAddressArray(string memory name) internal view returns (address[] memory) {
        if (bytes(vm.envOr(name, string(""))).length == 0) {
            return new address[](0);
        }
        return vm.envAddress(name, ",");
    }

    function _readUintArray(string memory name) internal view returns (uint256[] memory) {
        if (bytes(vm.envOr(name, string(""))).length == 0) {
            return new uint256[](0);
        }
        return vm.envUint(name, ",");
    }
}
