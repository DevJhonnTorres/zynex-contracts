// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../script/DeployMarket.s.sol";
import "../src/mocks/MockFeeToken.sol";

contract DeployMarketTest is Test {
    uint256 constant KEY = 0xA11CE;
    address constant OLD_USDT = 0x1725cd2965e4D57DB3C60DcB3F7CDD97D86B62A0;

    function setUp() public {
        vm.setEnv("PRIVATE_KEY", vm.toString(KEY));
        vm.setEnv("TREASURY_ADDRESS", vm.toString(address(0x7EA5)));
        vm.setEnv("ARBITRO_ADDRESS", vm.toString(address(0xA7B1)));
        vm.chainId(84532);
    }

    function test_deployScript_wiresModuleAndAllowsTokens() public {
        DeployMarket script = new DeployMarket();
        (MarketP2P market, DisputeModuleV2 dispute, MockWETH weth) = script.run();
        address deployer = vm.addr(KEY);

        assertEq(market.disputeModule(), address(dispute));
        assertEq(dispute.market(), address(market));
        assertEq(market.treasury(), address(0x7EA5));
        assertTrue(market.hasRole(market.DEFAULT_ADMIN_ROLE(), deployer));
        assertTrue(dispute.hasRole(dispute.ARBITER_ROLE(), address(0xA7B1)));
        assertTrue(market.tokenAllowed(OLD_USDT));
        assertTrue(market.tokenAllowed(address(weth)));
        MockFeeToken ft = new MockFeeToken();
        assertFalse(market.tokenAllowed(address(ft)));
    }

    function test_deployScript_revertsOnWrongChain() public {
        vm.chainId(8453);
        DeployMarket script = new DeployMarket();
        vm.expectRevert("DeployMarket: Base Sepolia only");
        script.run();
    }
}
