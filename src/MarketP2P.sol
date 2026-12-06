// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IDisputeModule {
    function register(uint256 orderId, address buyer, address seller) external;
}

/// @title MarketP2P
/// @notice Open P2P market: makers lock ERC20 tokens in ads, buyers take them by order.
contract MarketP2P is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum OrderState { NONE, WAITING_PAYMENT, PAID, RELEASED, CANCELLED, EXPIRED, DISPUTED, RESOLVED }

    struct Ad {
        address maker;
        address token;
        bool active;
        bytes3 fiat;
        uint32 paymentWindow;
        uint8 fills;
        bytes32 paymentMethod;
        uint256 total;
        uint256 minFill;
        uint256 remaining;
        uint256 price; // COP with 6 decimals per whole token
    }

    struct Order {
        uint256 adId;
        address buyer;
        uint256 amount;
        OrderState state;
        uint64 payDeadline;
        uint64 confirmDeadline;
        uint64 disputeStart;
    }

    uint256 public constant FEE_BPS = 100;
    uint256 public constant BPS = 10000;
    uint256 public constant MIN_FILL_BPS = 3000;
    uint8 public constant MAX_FILLS = 3;
    uint32 public constant MIN_WINDOW = 10 minutes;
    uint32 public constant MAX_WINDOW = 48 hours;
    uint64 public constant CONFIRM_WINDOW = 4 hours;
    uint64 public constant DISPUTE_TIMEOUT = 7 days;

    address public treasury;
    address public disputeModule;
    uint256 public adCount;
    uint256 public orderCount;

    mapping(address => bool) public tokenAllowed;
    mapping(uint256 => Ad) internal _ads;
    mapping(uint256 => Order) internal _orders;
    mapping(uint256 => mapping(address => bool)) internal _hasOpenOrder; // adId => buyer => open (non-terminal) order

    event AdCreated(
        uint256 indexed adId, address indexed maker, address indexed token,
        uint256 total, bytes3 fiat, uint256 price, bytes32 paymentMethod, uint32 paymentWindow
    );
    event AdClosed(uint256 indexed adId, address indexed maker, uint256 returned);
    event OrderOpened(
        uint256 indexed orderId, uint256 indexed adId, address indexed buyer, uint256 amount, uint64 payDeadline
    );
    event OrderPaid(uint256 indexed orderId, address indexed buyer, uint64 confirmDeadline);
    event OrderReleased(uint256 indexed orderId, address indexed buyer, uint256 amount, uint256 fee);
    event OrderCancelled(uint256 indexed orderId, address indexed by);
    event OrderExpired(uint256 indexed orderId, address indexed by);
    event DisputeOpened(uint256 indexed orderId, address indexed by);
    event DisputeResolved(uint256 indexed orderId, address indexed winner);
    event TokenAllowed(address indexed token, bool allowed);
    event TreasuryUpdated(address indexed treasury);
    event DisputeModuleUpdated(address indexed disputeModule);

    constructor(address admin, address treasury_, address disputeModule_) {
        require(admin != address(0) && treasury_ != address(0), "zero address");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        treasury = treasury_;
        disputeModule = disputeModule_;
    }

    // ---- Admin ----

    function setTokenAllowed(address token, bool allowed) external onlyRole(DEFAULT_ADMIN_ROLE) {
        tokenAllowed[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    function setTreasury(address treasury_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(treasury_ != address(0), "zero address");
        treasury = treasury_;
        emit TreasuryUpdated(treasury_);
    }

    function setDisputeModule(address disputeModule_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        disputeModule = disputeModule_;
        emit DisputeModuleUpdated(disputeModule_);
    }

    // ---- Ads ----

    function createAd(
        address token,
        uint256 total,
        bytes3 fiat,
        uint256 price,
        bytes32 paymentMethod,
        uint32 paymentWindow
    ) external nonReentrant returns (uint256 adId) {
        require(tokenAllowed[token], "token not allowed");
        require(total > 0, "zero amount");
        require(price > 0, "zero price");
        require(paymentWindow >= MIN_WINDOW && paymentWindow <= MAX_WINDOW, "invalid window");

        uint256 balBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), total);
        require(IERC20(token).balanceOf(address(this)) - balBefore == total, "fee-on-transfer token");

        adId = ++adCount;
        _ads[adId] = Ad({
            maker: msg.sender,
            token: token,
            active: true,
            fiat: fiat,
            paymentWindow: paymentWindow,
            fills: 0,
            paymentMethod: paymentMethod,
            total: total,
            minFill: (total * MIN_FILL_BPS) / BPS,
            remaining: total,
            price: price
        });
        emit AdCreated(adId, msg.sender, token, total, fiat, price, paymentMethod, paymentWindow);
    }

    /// @notice Returns the unreserved remainder to the maker; open orders stay reserved.
    function closeAd(uint256 adId) external nonReentrant {
        Ad storage ad = _ads[adId];
        require(ad.maker != address(0), "ad not found");
        require(msg.sender == ad.maker, "not maker");
        require(ad.active, "ad not active");

        uint256 amount = ad.remaining;
        ad.active = false;
        ad.remaining = 0;
        if (amount > 0) IERC20(ad.token).safeTransfer(ad.maker, amount);
        emit AdClosed(adId, ad.maker, amount);
    }

    // ---- Orders ----

    /// @notice Reserves `amount` of the ad for the caller until the pay deadline.
    function openOrder(uint256 adId, uint256 amount) external nonReentrant returns (uint256 orderId) {
        Ad storage ad = _ads[adId];
        require(ad.maker != address(0), "ad not found");
        require(ad.active, "ad not active");
        require(msg.sender != ad.maker, "maker cannot buy");
        require(amount > 0, "zero amount");
        require(ad.fills < MAX_FILLS, "max fills reached");
        require(amount <= ad.remaining, "exceeds remaining");
        require(!_hasOpenOrder[adId][msg.sender], "open order exists");
        if (ad.fills == MAX_FILLS - 1) {
            require(amount == ad.remaining, "last fill must take remainder");
        } else if (amount != ad.remaining) {
            require(amount >= ad.minFill, "below min fill");
        }

        ad.remaining -= amount;
        ad.fills += 1;
        _hasOpenOrder[adId][msg.sender] = true;

        orderId = ++orderCount;
        uint64 payDeadline = uint64(block.timestamp + ad.paymentWindow);
        _orders[orderId] = Order({
            adId: adId,
            buyer: msg.sender,
            amount: amount,
            state: OrderState.WAITING_PAYMENT,
            payDeadline: payDeadline,
            confirmDeadline: 0,
            disputeStart: 0
        });
        emit OrderOpened(orderId, adId, msg.sender, amount, payDeadline);
    }

    /// @notice Buyer cancels an order that is still waiting for payment.
    function cancelOrder(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        require(o.state == OrderState.WAITING_PAYMENT, "invalid state");
        require(msg.sender == o.buyer, "not buyer");
        o.state = OrderState.CANCELLED;
        _hasOpenOrder[o.adId][o.buyer] = false;
        _returnToAd(_ads[o.adId], o.amount);
        emit OrderCancelled(orderId, msg.sender);
    }

    /// @notice Anyone can expire an unpaid order once its pay deadline has passed.
    function expireOrder(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        require(o.state == OrderState.WAITING_PAYMENT, "invalid state");
        require(block.timestamp > o.payDeadline, "not expired");
        o.state = OrderState.EXPIRED;
        _hasOpenOrder[o.adId][o.buyer] = false;
        _returnToAd(_ads[o.adId], o.amount);
        emit OrderExpired(orderId, msg.sender);
    }

    /// @notice Buyer reports that the fiat payment was sent; starts the maker's confirmation window.
    function markPaid(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        require(o.state == OrderState.WAITING_PAYMENT, "invalid state");
        require(msg.sender == o.buyer, "not buyer");
        require(block.timestamp <= o.payDeadline, "pay deadline passed");
        o.state = OrderState.PAID;
        o.confirmDeadline = uint64(block.timestamp) + CONFIRM_WINDOW;
        emit OrderPaid(orderId, msg.sender, o.confirmDeadline);
    }

    /// @notice Maker confirms the fiat arrived; the buyer receives the tokens minus the protocol fee.
    function release(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        Ad storage ad = _ads[o.adId];
        require(o.state == OrderState.PAID, "invalid state");
        require(msg.sender == ad.maker, "not maker");
        _payBuyer(orderId, o, ad);
    }

    // ---- Disputes ----

    /// @notice Opens a dispute on a PAID order. The maker may do so at any time; the buyer only
    /// once the maker's confirmation window has expired. Only this order is frozen.
    function openDispute(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        Ad storage ad = _ads[o.adId];
        require(o.state == OrderState.PAID, "invalid state");
        if (msg.sender == ad.maker) {
            // allowed any time while PAID
        } else if (msg.sender == o.buyer) {
            require(block.timestamp > o.confirmDeadline, "confirm window open");
        } else {
            revert("not participant");
        }
        require(disputeModule != address(0), "no dispute module");
        o.state = OrderState.DISPUTED;
        o.disputeStart = uint64(block.timestamp);
        IDisputeModule(disputeModule).register(orderId, o.buyer, ad.maker);
        emit DisputeOpened(orderId, msg.sender);
    }

    /// @notice Applies the dispute module's verdict. Buyer wins: paid out with the 1% fee.
    /// Maker (seller) wins: amount returns to the ad (or maker wallet if closed), no fee.
    function resolveDispute(uint256 orderId, address winner) external nonReentrant {
        require(msg.sender == disputeModule, "not dispute module");
        Order storage o = _orders[orderId];
        Ad storage ad = _ads[o.adId];
        require(o.state == OrderState.DISPUTED, "invalid state");
        if (winner == o.buyer) {
            _payBuyer(orderId, o, ad);
        } else {
            require(winner == ad.maker, "invalid winner");
            _settleForMaker(o, ad);
        }
        o.state = OrderState.RESOLVED;
        emit DisputeResolved(orderId, winner);
    }

    /// @notice Anyone can close a dispute left unresolved for DISPUTE_TIMEOUT; the maker wins by default.
    function resolveStaleDispute(uint256 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        Ad storage ad = _ads[o.adId];
        require(o.state == OrderState.DISPUTED, "invalid state");
        require(block.timestamp >= uint256(o.disputeStart) + DISPUTE_TIMEOUT, "dispute not stale");
        _settleForMaker(o, ad);
        o.state = OrderState.RESOLVED;
        emit DisputeResolved(orderId, ad.maker);
    }

    /// @dev Maker-favoring outcome: clears the buyer's open-order flag and returns funds without fee.
    function _settleForMaker(Order storage o, Ad storage ad) internal {
        _hasOpenOrder[o.adId][o.buyer] = false;
        _returnToAd(ad, o.amount);
    }

    /// @dev Settles an order in the buyer's favor: marks it RELEASED, splits the fee and pays out.
    /// No access checks; callers must authorize. A released order stays counted as a completed fill.
    function _payBuyer(uint256 orderId, Order storage o, Ad storage ad) internal {
        o.state = OrderState.RELEASED;
        _hasOpenOrder[o.adId][o.buyer] = false;
        uint256 fee = (o.amount * FEE_BPS) / BPS;
        uint256 net = o.amount - fee;
        IERC20 token = IERC20(ad.token);
        token.safeTransfer(o.buyer, net);
        if (fee > 0) token.safeTransfer(treasury, fee);
        emit OrderReleased(orderId, o.buyer, net, fee);
    }

    /// @dev Frees a fill slot and gives the amount back: to the ad if active, else to the maker's wallet.
    function _returnToAd(Ad storage ad, uint256 amount) internal {
        ad.fills -= 1;
        if (ad.active) {
            ad.remaining += amount;
        } else {
            IERC20(ad.token).safeTransfer(ad.maker, amount);
        }
    }

    function getAd(uint256 adId) external view returns (Ad memory) {
        return _ads[adId];
    }

    function getOrder(uint256 orderId) external view returns (Order memory) {
        return _orders[orderId];
    }
}
