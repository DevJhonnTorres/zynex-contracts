// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/MarketP2P.sol";
import "../src/DisputeModuleV2.sol";
import "../src/MockUSDT.sol";
import "../src/mocks/MockWETH.sol";
import "../src/mocks/MockFeeToken.sol";

abstract contract Base is Test {
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address arbiter = makeAddr("arbiter");
    address maker = makeAddr("maker");
    address buyer = makeAddr("buyer");
    address buyer2 = makeAddr("buyer2");

    MockUSDT usdt;
    MockWETH weth;
    MarketP2P market;
    DisputeModuleV2 dispute;

    function setUp() public virtual {
        usdt = new MockUSDT();
        weth = new MockWETH();
        dispute = new DisputeModuleV2(admin, arbiter);
        market = new MarketP2P(admin, treasury, address(dispute));
        vm.prank(admin);
        dispute.setMarket(address(market));

        vm.startPrank(admin);
        market.setTokenAllowed(address(usdt), true);
        market.setTokenAllowed(address(weth), true);
        vm.stopPrank();

        usdt.mint(maker, 1_000_000e6);
        weth.mint(maker, 1_000e18);
        vm.prank(maker);
        usdt.approve(address(market), type(uint256).max);
        vm.prank(maker);
        weth.approve(address(market), type(uint256).max);
    }

    function _createAd(uint256 total) internal returns (uint256) {
        vm.prank(maker);
        return market.createAd(address(usdt), total, "COP", 4000e6, bytes32("NEQUI"), 1 hours);
    }
}
