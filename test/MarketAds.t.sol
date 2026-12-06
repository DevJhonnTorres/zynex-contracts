// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.t.sol";

contract MarketAdsTest is Base {
    function test_createAd_locksTokensAndStoresAd() public {
        uint256 id = _createAd(1000e6);
        assertEq(id, 1);
        assertEq(usdt.balanceOf(address(market)), 1000e6);
        MarketP2P.Ad memory ad = market.getAd(id);
        assertEq(ad.maker, maker);
        assertEq(ad.token, address(usdt));
        assertEq(ad.total, 1000e6);
        assertEq(ad.minFill, (1000e6 * 3000) / 10000);
        assertEq(ad.remaining, 1000e6);
        assertEq(ad.price, 4000e6);
        assertEq(ad.fills, 0);
        assertTrue(ad.active);
    }

    function test_createAd_revertsIfTokenNotAllowed() public {
        MockWETH other = new MockWETH();
        other.mint(maker, 10e18);
        vm.startPrank(maker);
        other.approve(address(market), type(uint256).max);
        vm.expectRevert("token not allowed");
        market.createAd(address(other), 1e18, "COP", 4000e6, bytes32("NEQUI"), 1 hours);
        vm.stopPrank();
    }

    function test_createAd_revertsOnFeeOnTransferToken() public {
        MockFeeToken ft = new MockFeeToken();
        vm.prank(admin);
        market.setTokenAllowed(address(ft), true);
        ft.mint(maker, 1000e18);
        vm.startPrank(maker);
        ft.approve(address(market), type(uint256).max);
        vm.expectRevert("fee-on-transfer token");
        market.createAd(address(ft), 100e18, "COP", 4000e6, bytes32("NEQUI"), 1 hours);
        vm.stopPrank();
    }

    function test_createAd_revertsOnWindowBelow10MinOrAbove48h() public {
        vm.startPrank(maker);
        vm.expectRevert("invalid window");
        market.createAd(address(usdt), 100e6, "COP", 4000e6, bytes32("NEQUI"), 9 minutes);
        vm.expectRevert("invalid window");
        market.createAd(address(usdt), 100e6, "COP", 4000e6, bytes32("NEQUI"), 48 hours + 1);
        vm.stopPrank();
    }

    function test_closeAd_returnsRemainingToMakerAndDeactivates() public {
        uint256 id = _createAd(1000e6);
        uint256 before = usdt.balanceOf(maker);
        vm.prank(maker);
        market.closeAd(id);
        assertEq(usdt.balanceOf(maker), before + 1000e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        MarketP2P.Ad memory ad = market.getAd(id);
        assertFalse(ad.active);
        assertEq(ad.remaining, 0);
    }

    function test_closeAd_onlyMaker() public {
        uint256 id = _createAd(1000e6);
        vm.prank(buyer);
        vm.expectRevert("not maker");
        market.closeAd(id);
    }

    function test_onlyAdminCanAllowToken() public {
        vm.prank(buyer);
        vm.expectRevert();
        market.setTokenAllowed(address(usdt), false);
        vm.prank(admin);
        market.setTokenAllowed(address(usdt), false);
        assertFalse(market.tokenAllowed(address(usdt)));
    }
}
