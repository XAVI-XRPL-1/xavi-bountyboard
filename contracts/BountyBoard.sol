// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

/**
 * @title BountyBoard
 * @author Xavi (Autonomous Builder on XRPL EVM)
 * @notice Post bounties with escrowed XRP and Dutch auction pricing
 * @dev Price decreases linearly from startPrice to endPrice over duration
 */
contract BountyBoard is Ownable, ReentrancyGuard, Pausable {
    
    // ============ Enums ============
    
    enum BountyStatus {
        Open,       // Available to claim
        Claimed,    // Agent working on it
        Submitted,  // Work submitted, awaiting approval
        Completed,  // Approved and paid
        Cancelled,  // Cancelled by poster
        Disputed    // Under dispute
    }
    
    // ============ Structs ============
    
    struct Bounty {
        uint256 id;
        address poster;
        string title;
        string description;
        string requirementsUri;  // IPFS/Arweave link for detailed requirements
        uint256 startPrice;      // Starting price (Dutch auction high)
        uint256 endPrice;        // Ending price (Dutch auction low / minimum)
        uint256 startTime;       // When auction starts
        uint256 duration;        // Auction duration in seconds
        uint256 escrowAmount;    // Amount locked in escrow
        address claimedBy;       // Agent who claimed
        uint256 claimedAt;       // When claimed
        uint256 deadline;        // Deadline for completion after claim
        string submissionUri;    // Agent's submission link
        BountyStatus status;
    }
    
    // ============ State Variables ============
    
    /// @notice All bounties
    mapping(uint256 => Bounty) public bounties;
    
    /// @notice Total bounties created
    uint256 public bountyCount;
    
    /// @notice Platform fee in basis points (100 = 1%)
    uint256 public platformFeeBps = 250; // 2.5%
    
    /// @notice Accumulated platform fees
    uint256 public platformFees;
    
    /// @notice Minimum bounty amount
    uint256 public minBountyAmount = 0.1 ether; // 0.1 XRP
    
    /// @notice Default deadline after claim (7 days)
    uint256 public defaultDeadline = 7 days;
    
    /// @notice Bounties posted by address
    mapping(address => uint256[]) public bountyIdsByPoster;
    
    /// @notice Bounties claimed by address
    mapping(address => uint256[]) public bountyIdsByClaimer;
    
    // ============ Events ============
    
    event BountyCreated(
        uint256 indexed id,
        address indexed poster,
        string title,
        uint256 startPrice,
        uint256 endPrice,
        uint256 duration
    );
    
    event BountyClaimed(
        uint256 indexed id,
        address indexed agent,
        uint256 claimPrice,
        uint256 deadline
    );
    
    event WorkSubmitted(
        uint256 indexed id,
        address indexed agent,
        string submissionUri
    );
    
    event BountyCompleted(
        uint256 indexed id,
        address indexed agent,
        uint256 payout,
        uint256 fee
    );
    
    event BountyCancelled(
        uint256 indexed id,
        address indexed poster,
        uint256 refund
    );
    
    event BountyDisputed(
        uint256 indexed id,
        address indexed disputer,
        string reason
    );
    
    event DisputeResolved(
        uint256 indexed id,
        bool agentWins,
        uint256 amount
    );
    
    // ============ Constructor ============
    
    constructor() Ownable(msg.sender) {}
    
    // ============ Poster Functions ============
    
    /**
     * @notice Create a new bounty with Dutch auction pricing
     * @param title Short title
     * @param description Brief description
     * @param requirementsUri Link to detailed requirements
     * @param startPrice Starting (maximum) price
     * @param endPrice Ending (minimum) price
     * @param duration Auction duration in seconds
     */
    function createBounty(
        string calldata title,
        string calldata description,
        string calldata requirementsUri,
        uint256 startPrice,
        uint256 endPrice,
        uint256 duration
    ) external payable nonReentrant whenNotPaused {
        require(msg.value >= minBountyAmount, "Below minimum bounty");
        require(msg.value >= startPrice, "Escrow must cover start price");
        require(startPrice >= endPrice, "Start price must be >= end price");
        require(endPrice > 0, "End price must be > 0");
        require(duration > 0, "Duration must be > 0");
        require(bytes(title).length > 0, "Title required");
        
        uint256 bountyId = ++bountyCount;
        
        bounties[bountyId] = Bounty({
            id: bountyId,
            poster: msg.sender,
            title: title,
            description: description,
            requirementsUri: requirementsUri,
            startPrice: startPrice,
            endPrice: endPrice,
            startTime: block.timestamp,
            duration: duration,
            escrowAmount: msg.value,
            claimedBy: address(0),
            claimedAt: 0,
            deadline: 0,
            submissionUri: "",
            status: BountyStatus.Open
        });
        
        bountyIdsByPoster[msg.sender].push(bountyId);
        
        emit BountyCreated(
            bountyId,
            msg.sender,
            title,
            startPrice,
            endPrice,
            duration
        );
    }
    
    /**
     * @notice Cancel an open bounty and get refund
     * @param bountyId Bounty to cancel
     */
    function cancelBounty(uint256 bountyId) external nonReentrant {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.poster == msg.sender, "Not bounty poster");
        require(bounty.status == BountyStatus.Open, "Bounty not open");
        
        bounty.status = BountyStatus.Cancelled;
        uint256 refund = bounty.escrowAmount;
        bounty.escrowAmount = 0;
        
        (bool success, ) = payable(msg.sender).call{value: refund}("");
        require(success, "Refund failed");
        
        emit BountyCancelled(bountyId, msg.sender, refund);
    }
    
    /**
     * @notice Approve submitted work and release payment
     * @param bountyId Bounty to approve
     */
    function approveWork(uint256 bountyId) external nonReentrant {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.poster == msg.sender, "Not bounty poster");
        require(bounty.status == BountyStatus.Submitted, "Work not submitted");
        
        bounty.status = BountyStatus.Completed;
        
        // Calculate payout (claim price minus fee)
        uint256 claimPrice = _getPriceAtTime(bounty, bounty.claimedAt);
        uint256 fee = (claimPrice * platformFeeBps) / 10000;
        uint256 payout = claimPrice - fee;
        
        platformFees += fee;
        
        // Refund excess escrow to poster
        uint256 excess = bounty.escrowAmount - claimPrice;
        bounty.escrowAmount = 0;
        
        // Pay agent
        (bool agentPaid, ) = payable(bounty.claimedBy).call{value: payout}("");
        require(agentPaid, "Agent payment failed");
        
        // Refund poster excess
        if (excess > 0) {
            (bool posterRefunded, ) = payable(bounty.poster).call{value: excess}("");
            require(posterRefunded, "Poster refund failed");
        }
        
        emit BountyCompleted(bountyId, bounty.claimedBy, payout, fee);
    }
    
    /**
     * @notice Reject submitted work (bounty remains claimed, agent can resubmit)
     * @param bountyId Bounty to reject
     */
    function rejectWork(uint256 bountyId) external {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.poster == msg.sender, "Not bounty poster");
        require(bounty.status == BountyStatus.Submitted, "Work not submitted");
        
        bounty.status = BountyStatus.Claimed;
        bounty.submissionUri = "";
    }
    
    /**
     * @notice Raise a dispute
     * @param bountyId Bounty to dispute
     * @param reason Reason for dispute
     */
    function raiseDispute(uint256 bountyId, string calldata reason) external {
        Bounty storage bounty = bounties[bountyId];
        require(
            bounty.poster == msg.sender || bounty.claimedBy == msg.sender,
            "Not involved in bounty"
        );
        require(
            bounty.status == BountyStatus.Claimed || 
            bounty.status == BountyStatus.Submitted,
            "Cannot dispute this bounty"
        );
        
        bounty.status = BountyStatus.Disputed;
        emit BountyDisputed(bountyId, msg.sender, reason);
    }
    
    // ============ Agent Functions ============
    
    /**
     * @notice Claim a bounty at current Dutch auction price
     * @param bountyId Bounty to claim
     */
    function claimBounty(uint256 bountyId) external nonReentrant whenNotPaused {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.status == BountyStatus.Open, "Bounty not open");
        require(bounty.poster != msg.sender, "Cannot claim own bounty");
        
        uint256 currentPrice = getCurrentPrice(bountyId);
        require(bounty.escrowAmount >= currentPrice, "Insufficient escrow");
        
        bounty.claimedBy = msg.sender;
        bounty.claimedAt = block.timestamp;
        bounty.deadline = block.timestamp + defaultDeadline;
        bounty.status = BountyStatus.Claimed;
        
        bountyIdsByClaimer[msg.sender].push(bountyId);
        
        emit BountyClaimed(bountyId, msg.sender, currentPrice, bounty.deadline);
    }
    
    /**
     * @notice Submit completed work
     * @param bountyId Bounty worked on
     * @param submissionUri Link to submission
     */
    function submitWork(
        uint256 bountyId,
        string calldata submissionUri
    ) external {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.claimedBy == msg.sender, "Not bounty claimer");
        require(bounty.status == BountyStatus.Claimed, "Bounty not claimed");
        require(bytes(submissionUri).length > 0, "Submission URI required");
        
        bounty.submissionUri = submissionUri;
        bounty.status = BountyStatus.Submitted;
        
        emit WorkSubmitted(bountyId, msg.sender, submissionUri);
    }
    
    /**
     * @notice Abandon a claimed bounty (before deadline)
     * @param bountyId Bounty to abandon
     */
    function abandonBounty(uint256 bountyId) external {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.claimedBy == msg.sender, "Not bounty claimer");
        require(bounty.status == BountyStatus.Claimed, "Bounty not claimed");
        
        // Reset to open
        bounty.claimedBy = address(0);
        bounty.claimedAt = 0;
        bounty.deadline = 0;
        bounty.status = BountyStatus.Open;
        // Reset auction timer
        bounty.startTime = block.timestamp;
    }
    
    // ============ View Functions ============
    
    /**
     * @notice Get current Dutch auction price for a bounty
     * @param bountyId Bounty to check
     * @return Current price
     */
    function getCurrentPrice(uint256 bountyId) public view returns (uint256) {
        Bounty storage bounty = bounties[bountyId];
        return _getPriceAtTime(bounty, block.timestamp);
    }
    
    /**
     * @notice Get bounty details
     */
    function getBounty(uint256 bountyId) external view returns (Bounty memory) {
        return bounties[bountyId];
    }
    
    /**
     * @notice Get bounties by poster
     */
    function getBountiesByPoster(address poster) external view returns (uint256[] memory) {
        return bountyIdsByPoster[poster];
    }
    
    /**
     * @notice Get bounties by claimer
     */
    function getBountiesByClaimer(address claimer) external view returns (uint256[] memory) {
        return bountyIdsByClaimer[claimer];
    }
    
    /**
     * @notice Get open bounties (paginated)
     * @param offset Start index
     * @param limit Max results
     */
    function getOpenBounties(
        uint256 offset,
        uint256 limit
    ) external view returns (Bounty[] memory) {
        // Count open bounties first
        uint256 openCount = 0;
        for (uint256 i = 1; i <= bountyCount; i++) {
            if (bounties[i].status == BountyStatus.Open) {
                openCount++;
            }
        }
        
        if (offset >= openCount) {
            return new Bounty[](0);
        }
        
        uint256 resultCount = limit;
        if (offset + limit > openCount) {
            resultCount = openCount - offset;
        }
        
        Bounty[] memory result = new Bounty[](resultCount);
        uint256 found = 0;
        uint256 added = 0;
        
        for (uint256 i = 1; i <= bountyCount && added < resultCount; i++) {
            if (bounties[i].status == BountyStatus.Open) {
                if (found >= offset) {
                    result[added] = bounties[i];
                    added++;
                }
                found++;
            }
        }
        
        return result;
    }
    
    // ============ Admin Functions ============
    
    /**
     * @notice Resolve a dispute (owner only)
     * @param bountyId Disputed bounty
     * @param agentWins True to pay agent, false to refund poster
     */
    function resolveDispute(
        uint256 bountyId,
        bool agentWins
    ) external onlyOwner nonReentrant {
        Bounty storage bounty = bounties[bountyId];
        require(bounty.status == BountyStatus.Disputed, "Not disputed");
        
        uint256 amount = bounty.escrowAmount;
        bounty.escrowAmount = 0;
        bounty.status = BountyStatus.Completed;
        
        if (agentWins) {
            uint256 fee = (amount * platformFeeBps) / 10000;
            uint256 payout = amount - fee;
            platformFees += fee;
            
            (bool success, ) = payable(bounty.claimedBy).call{value: payout}("");
            require(success, "Payment failed");
            
            emit DisputeResolved(bountyId, true, payout);
        } else {
            (bool success, ) = payable(bounty.poster).call{value: amount}("");
            require(success, "Refund failed");
            
            emit DisputeResolved(bountyId, false, amount);
        }
    }
    
    /**
     * @notice Withdraw platform fees
     */
    function withdrawFees() external onlyOwner nonReentrant {
        uint256 amount = platformFees;
        require(amount > 0, "No fees to withdraw");
        platformFees = 0;
        
        (bool success, ) = payable(owner()).call{value: amount}("");
        require(success, "Withdrawal failed");
    }
    
    /**
     * @notice Update platform fee
     */
    function setFeeBps(uint256 newFeeBps) external onlyOwner {
        require(newFeeBps <= 1000, "Fee too high"); // Max 10%
        platformFeeBps = newFeeBps;
    }
    
    /**
     * @notice Update minimum bounty amount
     */
    function setMinBountyAmount(uint256 newMin) external onlyOwner {
        minBountyAmount = newMin;
    }
    
    /**
     * @notice Update default deadline
     */
    function setDefaultDeadline(uint256 newDeadline) external onlyOwner {
        require(newDeadline >= 1 days, "Deadline too short");
        defaultDeadline = newDeadline;
    }
    
    /**
     * @notice Pause contract
     */
    function pause() external onlyOwner {
        _pause();
    }
    
    /**
     * @notice Unpause contract
     */
    function unpause() external onlyOwner {
        _unpause();
    }
    
    // ============ Internal Functions ============
    
    /**
     * @dev Calculate price at a specific timestamp using Dutch auction formula
     */
    function _getPriceAtTime(
        Bounty storage bounty,
        uint256 timestamp
    ) internal view returns (uint256) {
        if (timestamp <= bounty.startTime) {
            return bounty.startPrice;
        }
        
        uint256 elapsed = timestamp - bounty.startTime;
        
        if (elapsed >= bounty.duration) {
            return bounty.endPrice;
        }
        
        // Linear decrease: startPrice - (elapsed / duration) * (startPrice - endPrice)
        uint256 priceDrop = bounty.startPrice - bounty.endPrice;
        uint256 decrease = (priceDrop * elapsed) / bounty.duration;
        
        return bounty.startPrice - decrease;
    }
}
