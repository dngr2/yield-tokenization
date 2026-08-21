// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {YieldSplitter} from "../src/YieldSplitter.sol";

/// @notice Deploys a YieldSplitter over an existing ERC-4626 SY vault.
///
/// Env vars:
///   PRIVATE_KEY    deployer key
///   SY_VAULT       address of the ERC-4626 vault (the SY)
///   MATURITY       absolute expiry timestamp (must be in the future)
///   FEE_RECIPIENT  protocol fee recipient
///   FEE_BPS        protocol fee in bps (<= 500)
///   OWNER          owner allowed to tune the bounded fee/recipient
contract Deploy is Script {
    function run() external returns (YieldSplitter market) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address sy = vm.envAddress("SY_VAULT");
        uint256 maturity = vm.envUint("MATURITY");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        uint256 feeBps = vm.envUint("FEE_BPS");
        address owner = vm.envAddress("OWNER");

        vm.startBroadcast(pk);
        market = new YieldSplitter(IERC4626(sy), maturity, feeRecipient, feeBps, owner);
        vm.stopBroadcast();

        console2.log("YieldSplitter:", address(market));
        console2.log("PT:", address(market.PT()));
        console2.log("YT:", address(market.YT()));
        console2.log("maturity:", maturity);
    }
}
