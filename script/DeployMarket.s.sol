// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/MarketP2P.sol";
import "../src/DisputeModuleV2.sol";
import "../src/mocks/MockWETH.sol";

/// @notice Deploys MarketP2P + DisputeModuleV2 on Base Sepolia (testnet only).
/// The broadcaster becomes admin of both contracts (needed to wire them).
/// MockFeeToken is intentionally never deployed or allowlisted here.
contract DeployMarket is Script {
    uint256 internal constant BASE_SEPOLIA = 84532;
    // MockUSDT already deployed (deployments/base-sepolia.json)
    address internal constant DEFAULT_USDT = 0x1725cd2965e4D57DB3C60DcB3F7CDD97D86B62A0;

    function run() external returns (MarketP2P market, DisputeModuleV2 dispute, MockWETH weth) {
        // Mocks must never be allowlisted outside the testnet.
        require(block.chainid == BASE_SEPOLIA, "DeployMarket: Base Sepolia only");

        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        address treasury = vm.envOr("TREASURY_ADDRESS", deployer);
        address arbiter = vm.envOr("ARBITRO_ADDRESS", deployer);
        address usdt = vm.envOr("USDT_ADDRESS", DEFAULT_USDT);
        require(treasury != address(0), "DeployMarket: zero treasury");
        require(arbiter != address(0), "DeployMarket: zero arbiter");
        require(usdt != address(0), "DeployMarket: zero usdt");
        require(usdt.code.length > 0, "DeployMarket: usdt not a contract");

        vm.startBroadcast(deployerKey);

        dispute = new DisputeModuleV2(deployer, arbiter);
        market = new MarketP2P(deployer, treasury, address(dispute));
        dispute.setMarket(address(market));

        weth = new MockWETH();
        market.setTokenAllowed(usdt, true);
        market.setTokenAllowed(address(weth), true);

        vm.stopBroadcast();

        console.log("DisputeModuleV2:", address(dispute));
        console.log("MarketP2P:      ", address(market));
        console.log("MockWETH:       ", address(weth));
        console.log("MockUSDT (reused):", usdt);
        console.log("Admin:          ", deployer);
        console.log("Treasury:       ", treasury);
        console.log("Arbiter:        ", arbiter);
    }
}
