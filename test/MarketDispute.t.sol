// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.t.sol";

contract MarketDisputeTest is Base {
    uint256 constant TOTAL = 1000e6;
    uint256 adId;

    event DisputeOpened(uint256 indexed orderId, address indexed by);
    event DisputeResolved(uint256 indexed orderId, address indexed winner);

    function setUp() public override {
        super.setUp();
        adId = _createAd(TOTAL);
    }

    function _paid(address who, uint256 amount) internal returns (uint256 orderId) {
        vm.prank(who);
        orderId = market.openOrder(adId, amount);
        vm.prank(who);
        market.markPaid(orderId);
    }

    function _disputed(address who, uint256 amount) internal returns (uint256 orderId) {
        orderId = _paid(who, amount);
        vm.prank(maker);
        market.openDispute(orderId);
    }

    function _vote(address who, uint256 orderId, address winner) internal {
        vm.prank(who);
        dispute.vote(orderId, winner);
    }

    function test_openDispute_makerAnytimeWhilePaid() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.expectEmit(true, true, false, true);
        emit DisputeOpened(orderId, maker);
        vm.prank(maker);
        market.openDispute(orderId);

        MarketP2P.Order memory o = market.getOrder(orderId);
        assertEq(uint8(o.state), uint8(MarketP2P.OrderState.DISPUTED));
        assertEq(o.disputeStart, uint64(block.timestamp));
        (address b, address s, uint8 bv, uint8 sv, bool r) = dispute.getDispute(orderId);
        assertEq(b, buyer);
        assertEq(s, maker);
        assertEq(bv, 0);
        assertEq(sv, 0);
        assertFalse(r);
    }

    function test_openDispute_buyerOnlyAfterConfirmDeadline() public {
        uint256 orderId = _paid(buyer, TOTAL);
        uint64 deadline = market.getOrder(orderId).confirmDeadline;

        vm.prank(buyer);
        vm.expectRevert(bytes("confirm window open"));
        market.openDispute(orderId);

        vm.warp(deadline); // exactly at the deadline still not allowed
        vm.prank(buyer);
        vm.expectRevert(bytes("confirm window open"));
        market.openDispute(orderId);

        vm.warp(deadline + 1);
        vm.prank(buyer);
        market.openDispute(orderId);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.DISPUTED));
    }

    function test_openDispute_revertsForOutsider() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.warp(block.timestamp + 5 hours);
        vm.prank(buyer2);
        vm.expectRevert(bytes("not participant"));
        market.openDispute(orderId);
    }

    function test_openDispute_revertsUnlessPaid() public {
        vm.prank(buyer);
        uint256 orderId = market.openOrder(adId, 500e6);
        vm.prank(maker);
        vm.expectRevert(bytes("invalid state"));
        market.openDispute(orderId); // WAITING_PAYMENT

        vm.prank(buyer);
        market.markPaid(orderId);
        vm.prank(maker);
        market.release(orderId);
        vm.prank(maker);
        vm.expectRevert(bytes("invalid state"));
        market.openDispute(orderId); // RELEASED

        uint256 o2 = _disputed(buyer2, 500e6);
        vm.prank(maker);
        vm.expectRevert(bytes("invalid state"));
        market.openDispute(o2); // already DISPUTED
    }

    function test_release_stillWorksAfterConfirmDeadline() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.warp(market.getOrder(orderId).confirmDeadline + 1 days);
        vm.prank(maker);
        market.release(orderId);
        assertEq(usdt.balanceOf(buyer), 990e6);
        assertEq(usdt.balanceOf(treasury), 10e6);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.RELEASED));
    }

    function test_twoVotesForBuyer_releasesWithFee() public {
        uint256 orderId = _disputed(buyer, 400e6);
        _vote(buyer, orderId, buyer);
        assertEq(usdt.balanceOf(buyer), 0); // one vote is not enough
        vm.expectEmit(true, true, false, true);
        emit DisputeResolved(orderId, buyer);
        _vote(arbiter, orderId, buyer);

        assertEq(usdt.balanceOf(buyer), 396e6);
        assertEq(usdt.balanceOf(treasury), 4e6);
        assertEq(usdt.balanceOf(address(market)), 600e6); // only the ad remainder is left
        MarketP2P.Order memory o = market.getOrder(orderId);
        assertEq(uint8(o.state), uint8(MarketP2P.OrderState.RESOLVED));
        (,,,, bool r) = dispute.getDispute(orderId);
        assertTrue(r);
        // the buyer's open-order flag is cleared: they can order from the ad again
        // (fill stays consumed, like a released order)
        assertEq(market.getAd(adId).fills, 1);
        assertEq(market.getAd(adId).remaining, 600e6);
        vm.prank(buyer);
        market.openOrder(adId, 300e6);
    }

    function test_twoVotesForMaker_returnsToAdWithoutFee_andFreesFillSlot() public {
        uint256 orderId = _disputed(buyer, 400e6);
        assertEq(market.getAd(adId).fills, 1);
        assertEq(market.getAd(adId).remaining, 600e6);

        _vote(maker, orderId, maker);
        vm.expectEmit(true, true, false, true);
        emit DisputeResolved(orderId, maker);
        _vote(arbiter, orderId, maker);

        assertEq(usdt.balanceOf(buyer), 0);
        assertEq(usdt.balanceOf(treasury), 0);
        assertEq(usdt.balanceOf(address(market)), TOTAL);
        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, TOTAL);
        assertEq(ad.fills, 0);
        assertTrue(ad.active);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.RESOLVED));
        // buyer can open a new order on the same ad
        vm.prank(buyer);
        market.openOrder(adId, 400e6);
    }

    function test_twoVotesForMaker_adClosed_sendsToMakerWallet() public {
        uint256 orderId = _disputed(buyer, 400e6);
        vm.prank(maker);
        market.closeAd(adId); // returns the 600e6 remainder
        uint256 makerBefore = usdt.balanceOf(maker);

        _vote(buyer, orderId, maker);
        _vote(maker, orderId, maker);

        assertEq(usdt.balanceOf(maker), makerBefore + 400e6);
        assertEq(usdt.balanceOf(address(market)), 0);
        assertEq(usdt.balanceOf(treasury), 0);
        assertEq(market.getAd(adId).remaining, 0);
        assertEq(market.getAd(adId).fills, 0);
    }

    function test_buyerAndSellerVoteSplit_arbiterBreaksTie() public {
        uint256 orderId = _disputed(buyer, TOTAL);
        _vote(buyer, orderId, buyer);
        _vote(maker, orderId, maker);
        (,, uint8 bv, uint8 sv, bool r) = dispute.getDispute(orderId);
        assertEq(bv, 1);
        assertEq(sv, 1);
        assertFalse(r);
        _vote(arbiter, orderId, buyer);
        assertEq(usdt.balanceOf(buyer), 990e6);
    }

    function test_vote_revertsForOutsiderAndDoubleVote() public {
        uint256 orderId = _disputed(buyer, TOTAL);

        vm.prank(buyer2);
        vm.expectRevert(bytes("not a voter"));
        dispute.vote(orderId, buyer);

        _vote(buyer, orderId, maker);
        vm.prank(buyer);
        vm.expectRevert(bytes("already voted"));
        dispute.vote(orderId, maker);

        vm.prank(maker);
        vm.expectRevert(bytes("invalid winner"));
        dispute.vote(orderId, buyer2);

        vm.prank(maker);
        vm.expectRevert(bytes("dispute not found"));
        dispute.vote(999, maker);
    }

    function test_vote_onlyOneArbiterVoteCounts_evenWithTwoRoleHolders() public {
        address arbiter2 = makeAddr("arbiter2");
        bytes32 role = dispute.ARBITER_ROLE();
        vm.prank(admin);
        dispute.grantRole(role, arbiter2);
        uint256 orderId = _disputed(buyer, TOTAL);

        _vote(arbiter, orderId, buyer);
        vm.prank(arbiter2);
        vm.expectRevert(bytes("arbiter already voted"));
        dispute.vote(orderId, buyer);

        (,, uint8 bv,, bool r) = dispute.getDispute(orderId);
        assertEq(bv, 1);
        assertFalse(r);
        assertEq(usdt.balanceOf(buyer), 0);

        // a role holder plus a party still resolves
        _vote(maker, orderId, buyer);
        assertEq(usdt.balanceOf(buyer), 990e6);
    }

    function test_vote_revertsAfterResolved() public {
        uint256 orderId = _disputed(buyer, TOTAL);
        _vote(buyer, orderId, buyer);
        _vote(arbiter, orderId, buyer);
        vm.prank(maker);
        vm.expectRevert(bytes("already resolved"));
        dispute.vote(orderId, maker);
    }

    function test_dispute_isolatedToOneOrder_adStaysActive() public {
        vm.prank(buyer);
        uint256 o1 = market.openOrder(adId, 400e6);
        vm.prank(buyer2);
        uint256 o2 = market.openOrder(adId, 400e6);
        vm.prank(buyer);
        market.markPaid(o1);
        vm.prank(buyer2);
        market.markPaid(o2);

        vm.prank(maker);
        market.openDispute(o1);

        assertTrue(market.getAd(adId).active);
        assertEq(uint8(market.getOrder(o2).state), uint8(MarketP2P.OrderState.PAID));
        // the other order settles normally
        vm.prank(maker);
        market.release(o2);
        assertEq(usdt.balanceOf(buyer2), 396e6);
        assertEq(uint8(market.getOrder(o1).state), uint8(MarketP2P.OrderState.DISPUTED));
        // and a new order can still be opened (200e6 remaining, fills=2 -> last fill takes the rest)
        address buyer3 = makeAddr("buyer3");
        vm.prank(buyer3);
        market.openOrder(adId, 200e6);
    }

    function test_resolveStaleDispute_revertsBefore7Days_returnsToMakerAfter() public {
        uint256 orderId = _disputed(buyer, 400e6);
        uint64 start = market.getOrder(orderId).disputeStart;

        vm.warp(start + 7 days - 1);
        vm.expectRevert(bytes("dispute not stale"));
        market.resolveStaleDispute(orderId);

        vm.warp(start + 7 days);
        vm.expectEmit(true, true, false, true);
        emit DisputeResolved(orderId, maker);
        vm.prank(buyer2); // anyone
        market.resolveStaleDispute(orderId);

        assertEq(usdt.balanceOf(buyer), 0);
        assertEq(usdt.balanceOf(treasury), 0);
        assertEq(usdt.balanceOf(address(market)), TOTAL);
        MarketP2P.Ad memory ad = market.getAd(adId);
        assertEq(ad.remaining, TOTAL);
        assertEq(ad.fills, 0);
        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.RESOLVED));

        vm.expectRevert(bytes("invalid state"));
        market.resolveStaleDispute(orderId); // no double resolution
    }

    function test_vote_afterStaleResolution_revertsCleanly() public {
        uint256 orderId = _disputed(buyer, TOTAL);
        vm.warp(block.timestamp + 7 days);
        market.resolveStaleDispute(orderId);
        uint256 marketBal = usdt.balanceOf(address(market));

        // the module does not know about the stale resolution; the deciding vote must revert in the market
        _vote(buyer, orderId, buyer);
        vm.prank(arbiter);
        vm.expectRevert(bytes("invalid state"));
        dispute.vote(orderId, buyer);

        assertEq(uint8(market.getOrder(orderId).state), uint8(MarketP2P.OrderState.RESOLVED));
        assertEq(usdt.balanceOf(address(market)), marketBal);
        assertEq(usdt.balanceOf(buyer), 0);
        assertEq(usdt.balanceOf(treasury), 0);
    }

    function test_resolveStaleDispute_revertsIfNotDisputed() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(bytes("invalid state"));
        market.resolveStaleDispute(orderId);
    }

    function test_staleDispute_adClosed_sendsToMakerWallet() public {
        uint256 orderId = _disputed(buyer, TOTAL);
        vm.prank(maker);
        market.closeAd(adId); // nothing remaining
        uint256 makerBefore = usdt.balanceOf(maker);
        vm.warp(block.timestamp + 7 days);
        market.resolveStaleDispute(orderId);
        assertEq(usdt.balanceOf(maker), makerBefore + TOTAL);
        assertEq(usdt.balanceOf(address(market)), 0);
    }

    function test_resolveDispute_onlyDisputeModule() public {
        uint256 orderId = _disputed(buyer, TOTAL);
        vm.prank(maker);
        vm.expectRevert(bytes("not dispute module"));
        market.resolveDispute(orderId, buyer);
        vm.prank(admin);
        vm.expectRevert(bytes("not dispute module"));
        market.resolveDispute(orderId, buyer);
        vm.prank(arbiter);
        vm.expectRevert(bytes("not dispute module"));
        market.resolveDispute(orderId, maker);
    }

    function test_resolveDispute_revertsIfNotDisputed() public {
        uint256 orderId = _paid(buyer, TOTAL);
        vm.prank(address(dispute));
        vm.expectRevert(bytes("invalid state"));
        market.resolveDispute(orderId, buyer);
    }

    function test_register_onlyMarket() public {
        vm.prank(maker);
        vm.expectRevert(bytes("not market"));
        dispute.register(1, buyer, maker);
    }

    function test_setMarket_onlyOnce() public {
        DisputeModuleV2 m = new DisputeModuleV2(admin, arbiter);
        vm.prank(maker);
        vm.expectRevert();
        m.setMarket(address(market));

        vm.prank(admin);
        m.setMarket(address(market));
        assertEq(m.market(), address(market));
        vm.prank(admin);
        vm.expectRevert(bytes("market already set"));
        m.setMarket(address(0xBEEF));
    }
}
