// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IMarketP2P {
    function resolveDispute(uint256 orderId, address winner) external;
}

/// @title DisputeModuleV2
/// @notice 2-of-3 voting (buyer, seller, arbiter) for MarketP2P order disputes, keyed by orderId.
contract DisputeModuleV2 is AccessControl, ReentrancyGuard {
    bytes32 public constant ARBITER_ROLE = keccak256("ARBITER_ROLE");

    struct Dispute {
        address buyer;
        address seller;
        uint8 buyerVotes;
        uint8 sellerVotes;
        bool resolved;
        bool arbiterVoted;
    }

    address public market;
    mapping(uint256 => Dispute) internal _disputes;
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    event MarketSet(address indexed market);
    event DisputeRegistered(uint256 indexed orderId, address indexed buyer, address indexed seller);
    event Voted(uint256 indexed orderId, address indexed voter, address indexed winner);
    event DisputeFinalized(uint256 indexed orderId, address indexed winner);

    constructor(address admin, address arbiter) {
        require(admin != address(0) && arbiter != address(0), "zero address");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ARBITER_ROLE, arbiter);
    }

    /// @notice Links the market; callable once by the admin.
    function setMarket(address market_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(market == address(0), "market already set");
        require(market_ != address(0), "zero address");
        market = market_;
        emit MarketSet(market_);
    }

    /// @notice Opens a dispute record for an order. Only the market can call it.
    function register(uint256 orderId, address buyer, address seller) external {
        require(msg.sender == market && market != address(0), "not market");
        require(buyer != address(0) && seller != address(0), "zero address");
        Dispute storage d = _disputes[orderId];
        require(d.buyer == address(0), "already registered");
        d.buyer = buyer;
        d.seller = seller;
        emit DisputeRegistered(orderId, buyer, seller);
    }

    /// @notice Buyer, seller or arbiter votes for the buyer or the seller; two equal votes resolve it.
    function vote(uint256 orderId, address winner) external nonReentrant {
        Dispute storage d = _disputes[orderId];
        require(d.buyer != address(0), "dispute not found");
        require(!d.resolved, "already resolved");
        require(
            msg.sender == d.buyer || msg.sender == d.seller || hasRole(ARBITER_ROLE, msg.sender),
            "not a voter"
        );
        require(winner == d.buyer || winner == d.seller, "invalid winner");
        require(!hasVoted[orderId][msg.sender], "already voted");

        if (msg.sender != d.buyer && msg.sender != d.seller) {
            // several accounts may hold ARBITER_ROLE, but only one arbiter vote counts per dispute
            require(!d.arbiterVoted, "arbiter already voted");
            d.arbiterVoted = true;
        }
        hasVoted[orderId][msg.sender] = true;
        uint8 count;
        if (winner == d.buyer) {
            count = ++d.buyerVotes;
        } else {
            count = ++d.sellerVotes;
        }
        emit Voted(orderId, msg.sender, winner);

        if (count >= 2) {
            d.resolved = true;
            emit DisputeFinalized(orderId, winner);
            IMarketP2P(market).resolveDispute(orderId, winner);
        }
    }

    function getDispute(uint256 orderId)
        external
        view
        returns (address buyer, address seller, uint8 buyerVotes, uint8 sellerVotes, bool resolved)
    {
        Dispute storage d = _disputes[orderId];
        return (d.buyer, d.seller, d.buyerVotes, d.sellerVotes, d.resolved);
    }
}
