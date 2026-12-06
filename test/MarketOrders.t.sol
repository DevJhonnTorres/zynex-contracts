// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.t.sol";

contract MarketOrdersTest is Base {
    uint256 constant TOTAL = 1000e6;
    uint256 adId;

    event OrderOpened(
        uint256 indexed orderId, uint256 indexed adId, address indexed buyer, uint256 amount, uint64 payDeadline
    );
    event OrderCancelled(uint256 indexed orderId, address indexed by);
    event OrderExpired(uint256 indexed orderId, address indexed by);

    function setUp() public override {
        super.setUp();
        adId = _createAd(TOTAL);
    }

    function _open(address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        return market.openOrder(adId, amount);
    }

    function test_openOrder_reservesAmountAndSetsDeadline() public {
        vm.expectEmit(true, true, true, true);
        emit OrderOpened(1, adId, buyer, 400e6, uint64(block.timestamp + 1 hours));
        uint256 orderId = _open(buyer, 400e6);

        assertEq(orderId, 1);
        assertEq(market.orderCount(), 1);
        MarketP2P.Order memory o = market.getOrder(orderId);
        assertEq(o.adId, adId);
        assertEq(o.buyer, buyer);
        assertEq(o.amount, 400e6);
        assertEq(uint8(o.state), uint8(MarketP2P.OrderState.WAITING_PAYMENT));
        assertEq(o.payDeadline, uint64(block.timestamp + 1 hours));
        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, 600e6);
        assertEq(ad.fills, 1);
    }

    function test_openOrder_revertsBelowMinFillUnlessRemainder() public {
        vm.expectRevert(bytes("below min fill"));
        _open(buyer, 299e6);

        _open(buyer, 700e6); // remaining 300e6 == minFill
        // remainder smaller than minFill is allowed only when taking all of it
        _open(buyer2, 300e6);
    }

    function test_thirdFillMustTakeAllRemaining() public {
        address buyer3 = makeAddr("buyer3");
        _open(buyer, 400e6);
        _open(buyer2, 300e6); // remaining 300e6, fills == 2
        vm.expectRevert(bytes("last fill must take remainder"));
        _open(buyer3, 200e6);
        _open(buyer3, 300e6);

        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, 0);
        assertEq(ad.fills, 3);
    }

    function test_remainderBelow30PercentCanBeBought() public {
        _open(buyer, 800e6); // remaining 200e6 < minFill 300e6
        uint256 orderId = _open(buyer2, 200e6);
        assertEq(market.getOrder(orderId).amount, 200e6);
        assertEq(market.getAd(adId).remaining, 0);
    }

    function test_openOrder_revertsForMakerAndForSecondOpenOrderSameBuyer() public {
        vm.expectRevert(bytes("maker cannot buy"));
        _open(maker, 400e6);

        _open(buyer, 400e6);
        vm.expectRevert(bytes("open order exists"));
        _open(buyer, 300e6);
    }

    function test_openOrder_revertsOnClosedAd() public {
        vm.prank(maker);
        market.closeAd(adId);
        vm.expectRevert(bytes("ad not active"));
        _open(buyer, 400e6);
    }

    function test_openOrder_revertsOnUnknownAdAndOverRemaining() public {
        vm.prank(buyer);
        vm.expectRevert(bytes("ad not found"));
        market.openOrder(99, 400e6);

        vm.expectRevert(bytes("exceeds remaining"));
        _open(buyer, TOTAL + 1);
    }

    function test_openOrder_revertsOnZeroAmount() public {
        vm.expectRevert(bytes("zero amount"));
        _open(buyer, 0);
    }

    function test_cancelOrder_returnsAmountAndFreesFillSlot() public {
        uint256 orderId = _open(buyer, 400e6);

        vm.expectRevert(bytes("not buyer"));
        vm.prank(buyer2);
        market.cancelOrder(orderId);

        vm.expectEmit(true, true, false, true);
        emit OrderCancelled(orderId, buyer);
        vm.prank(buyer);
        market.cancelOrder(orderId);

        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, TOTAL);
        assertEq(ad.fills, 0);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.CANCELLED));

        vm.expectRevert(bytes("invalid state"));
        vm.prank(buyer);
        market.cancelOrder(orderId);

        // buyer may open a new order after cancelling
        _open(buyer, 400e6);
    }

    function test_expireOrder_permissionlessAfterDeadline_revertsBefore() public {
        uint256 orderId = _open(buyer, 400e6);
        uint64 deadline = market.getOrder(orderId).payDeadline;

        vm.warp(deadline); // not strictly after
        vm.expectRevert(bytes("not expired"));
        market.expireOrder(orderId);

        vm.warp(deadline + 1);
        address stranger = makeAddr("stranger");
        vm.expectEmit(true, true, false, true);
        emit OrderExpired(orderId, stranger);
        vm.prank(stranger);
        market.expireOrder(orderId);

        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, TOTAL);
        assertEq(ad.fills, 0);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.EXPIRED));

        vm.expectRevert(bytes("invalid state"));
        market.expireOrder(orderId);
    }

    function test_cancelledAndExpiredOrdersDoNotCountTowardMaxFills() public {
        address buyer3 = makeAddr("buyer3");
        address buyer4 = makeAddr("buyer4");

        uint256 o1 = _open(buyer, 300e6);
        uint256 o2 = _open(buyer2, 300e6);
        vm.prank(buyer);
        market.cancelOrder(o1);
        vm.warp(block.timestamp + 1 hours + 1);
        market.expireOrder(o2);
        assertEq(market.getAd(adId).fills, 0);

        // three fresh fills still possible
        _open(buyer, 300e6);
        _open(buyer2, 300e6);
        _open(buyer3, 400e6);
        assertEq(market.getAd(adId).fills, 3);
        vm.expectRevert(bytes("max fills reached"));
        _open(buyer4, 1);
    }

    function test_cancelOrder_onClosedAd_returnsToMakerWallet() public {
        uint256 orderId = _open(buyer, 400e6);
        vm.prank(maker);
        market.closeAd(adId); // returns 600e6, 400e6 stays reserved

        uint256 before = usdt.balanceOf(maker);
        vm.prank(buyer);
        market.cancelOrder(orderId);

        assertEq(usdt.balanceOf(maker), before + 400e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        assertEq(market.getAd(adId).remaining, 0);
    }

    function test_expireOrder_onClosedAd_returnsToMakerWallet() public {
        uint256 orderId = _open(buyer, 400e6);
        vm.prank(maker);
        market.closeAd(adId);

        vm.warp(block.timestamp + 1 hours + 1);
        uint256 before = usdt.balanceOf(maker);
        market.expireOrder(orderId);

        assertEq(usdt.balanceOf(maker), before + 400e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        assertEq(market.getAd(adId).remaining, 0);
    }
}
