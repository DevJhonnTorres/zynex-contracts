// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.t.sol";

contract MarketSettleTest is Base {
    uint256 constant TOTAL = 1000e6;
    uint256 adId;

    event OrderPaid(uint256 indexed orderId, address indexed buyer, uint64 confirmDeadline);
    event OrderReleased(uint256 indexed orderId, address indexed buyer, uint256 amount, uint256 fee);

    function setUp() public override {
        super.setUp();
        adId = _createAd(TOTAL);
    }

    function _open(address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        return market.openOrder(adId, amount);
    }

    function _paid(address who, uint256 amount) internal returns (uint256 orderId) {
        orderId = _open(who, amount);
        vm.prank(who);
        market.markPaid(orderId);
    }

    function test_markPaid_setsConfirmDeadlineAndState() public {
        uint256 orderId = _open(buyer, TOTAL);
        vm.expectEmit(true, true, false, true);
        emit OrderPaid(orderId, buyer, uint64(block.timestamp + 4 hours));
        vm.prank(buyer);
        market.markPaid(orderId);

        MarketP2P.Order memory o = market.getOrder(orderId);
        assertEq(uint8(o.state), uint8(MarketP2P.OrderState.PAID));
        assertEq(o.confirmDeadline, uint64(block.timestamp + 4 hours));
    }

    function test_markPaid_onlyBuyer() public {
        uint256 orderId = _open(buyer, TOTAL);
        vm.prank(maker);
        vm.expectRevert(bytes("not buyer"));
        market.markPaid(orderId);
        vm.prank(buyer2);
        vm.expectRevert(bytes("not buyer"));
        market.markPaid(orderId);
    }

    function test_markPaid_revertsAfterPayDeadline() public {
        uint256 orderId = _open(buyer, TOTAL);
        uint64 deadline = market.getOrder(orderId).payDeadline;

        vm.warp(deadline + 1);
        vm.prank(buyer);
        vm.expectRevert(bytes("pay deadline passed"));
        market.markPaid(orderId);

        // exactly at the deadline is still allowed
        vm.warp(deadline);
        vm.prank(buyer);
        market.markPaid(orderId);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.PAID));
    }

    function test_markPaid_revertsWhenNotWaitingPayment() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.prank(buyer);
        vm.expectRevert(bytes("invalid state"));
        market.markPaid(orderId);
    }

    function test_release_paysBuyerNetAndTreasuryOnePercent() public {
        uint256 orderId = _paid(buyer, TOTAL);

        vm.expectEmit(true, true, false, true);
        emit OrderReleased(orderId, buyer, 990e6, 10e6);
        vm.prank(maker);
        market.release(orderId);

        assertEq(usdt.balanceOf(buyer), 990e6);
        assertEq(usdt.balanceOf(treasury), 10e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.RELEASED));
    }

    function test_release_revertsForNonMakerAndSecondCall() public {
        uint256 orderId = _paid(buyer, TOTAL);

        vm.prank(buyer);
        vm.expectRevert(bytes("not maker"));
        market.release(orderId);
        vm.prank(buyer2);
        vm.expectRevert(bytes("not maker"));
        market.release(orderId);

        vm.prank(maker);
        market.release(orderId);
        vm.prank(maker);
        vm.expectRevert(bytes("invalid state"));
        market.release(orderId);
        assertEq(usdt.balanceOf(buyer), 990e6);
        assertEq(usdt.balanceOf(treasury), 10e6);
    }

    function test_release_revertsWhenNotPaid() public {
        uint256 orderId = _open(buyer, TOTAL);
        vm.prank(maker);
        vm.expectRevert(bytes("invalid state"));
        market.release(orderId);
    }

    function test_release_keepsFillsAndFreesBuyerSlot() public {
        uint256 orderId = _paid(buyer, 400e6);
        vm.prank(maker);
        market.release(orderId);

        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.fills, 1); // a released order is a completed fill
        assertEq(ad.remaining, 600e6);

        // the buyer may open a new order on the same ad (flag cleared)
        uint256 second = _open(buyer, 600e6);
        assertEq(second, 2);
    }

    function test_release_dustAmountHasZeroFeeAndDoesNotRevert() public {
        // 6 decimals: 99 base units -> fee 0
        uint256 id6 = _adAndPaid(address(usdt), 99);
        vm.prank(maker);
        market.release(id6);
        assertEq(usdt.balanceOf(buyer), 99);
        assertEq(usdt.balanceOf(treasury), 0);

        // 18 decimals: 99 wei -> fee 0
        uint256 idW = _adAndPaid(address(weth), 99);
        vm.prank(maker);
        market.release(idW);
        assertEq(weth.balanceOf(buyer), 99);
        assertEq(weth.balanceOf(treasury), 0);
        assertEq(weth.balanceOf(address(market)), 0);
    }

    function _adAndPaid(address token, uint256 amount) internal returns (uint256 orderId) {
        vm.prank(maker);
        uint256 id = market.createAd(token, amount, "COP", 4000e6, bytes32("NEQUI"), 1 hours);
        vm.prank(buyer);
        orderId = market.openOrder(id, amount);
        vm.prank(buyer);
        market.markPaid(orderId);
    }

    function test_release_onClosedAd_paysBuyerAndLeavesNoStuckBalance() public {
        uint256 orderId = _paid(buyer, 400e6);
        vm.prank(maker);
        market.closeAd(adId); // returns 600e6 remainder, 400e6 stays reserved
        assertEq(usdt.balanceOf(address(market)), 400e6);

        vm.prank(maker);
        market.release(orderId);

        assertEq(usdt.balanceOf(buyer), 396e6);
        assertEq(usdt.balanceOf(treasury), 4e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        assertEq(usdt.balanceOf(maker), 1_000_000e6 - 400e6);
    }

    function test_setTreasury_nextReleaseFeeGoesToNewTreasury() public {
        address newTreasury = makeAddr("newTreasury");
        vm.prank(maker);
        vm.expectRevert();
        market.setTreasury(newTreasury);
        vm.prank(admin);
        vm.expectRevert(bytes("zero address"));
        market.setTreasury(address(0));

        vm.prank(admin);
        market.setTreasury(newTreasury);
        assertEq(market.treasury(), newTreasury);

        uint256 orderId = _paid(buyer, TOTAL);
        vm.prank(maker);
        market.release(orderId);
        assertEq(usdt.balanceOf(newTreasury), 10e6);
        assertEq(usdt.balanceOf(treasury), 0);
        assertEq(usdt.balanceOf(buyer), 990e6);
    }
}
