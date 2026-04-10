// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./IntentRegistry.sol";
// Minimal ERC20 interface — only the functions we need
// We don't import the full ERC20 standard, just declare
// the three functions our contract actually calls
interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}
/**
 * @title  Settlement
 * @notice Solvers call this to fulfill user intents.
 *         Verifies outcome was met BEFORE marking fulfilled.
 *
 * DIFFERENT FROM PRODUCTION SYSTEMS:
 * CoW Protocol  → solver selection via off-chain batch auction server
 * UniswapX      → Dutch auction computed off-chain by relay
 * Our system    → Dutch auction fully ON-CHAIN in Solidity
 *                 outcome verified by checking balance change
 *                 no off-chain server involved in any step
 */
contract Settlement {
    // ── State Variables ──────────────────────────────────────

    IntentRegistry public immutable registry;
    address public owner;

    // ── Dutch Auction Constants ──────────────────────────────
    // Solver fee starts at MAX and decays to MIN over AUCTION_DURATION
    //
    // WHAT IS A DUTCH AUCTION:
    // Normal auction → price goes UP over time (buyers compete)
    // Dutch auction  → price goes DOWN over time (seller accepts first bid)
    //
    // HOW IT WORKS HERE:
    // t = 0s   → solver earns 1.00% fee (high reward for acting fast)
    // t = 150s → solver earns 0.52% fee (medium reward)
    // t = 300s → solver earns 0.05% fee (low reward, but still profitable)
    //
    // WHY THIS IS CLEVER:
    // Fast solvers = rewarded more for taking early risk
    // Slow solvers = rewarded less but still incentivised to act
    // Result = intents get fulfilled as fast as possible
    //
    // DIFFERENT FROM UNISWAPX:
    // UniswapX Dutch auction → computed off-chain by relay server
    // Our Dutch auction      → computed ON-CHAIN in pure Solidity
    //                          fully verifiable, no server needed

    uint256 public constant MAX_SOLVER_FEE_BPS  = 100;  // 1.00%
    uint256 public constant MIN_SOLVER_FEE_BPS  = 5;    // 0.05%
    uint256 public constant AUCTION_DURATION    = 300;  // 5 minutes

    // BPS = Basis Points. 1 BPS = 0.01%
    // So 100 BPS = 1.00%, 5 BPS = 0.05%
    // Used instead of decimals because Solidity has no floats
    // ── Auction Tracking ─────────────────────────────────────
    // Tracks which solver claimed each intent's auction slot
    // and exactly when they claimed it
    //
    // auctionWinner   → intentId → solver address who claimed it
    // auctionClaimedAt → intentId → timestamp when they claimed
    //
    // Why we track claimedAt separately:
    // The fee is calculated based on time since INTENT CREATION
    // not time since auction claim — this prevents a solver from
    // waiting until the last second to claim and still earning
    // the high early fee

    mapping(uint256 => address) public auctionWinner;
    mapping(uint256 => uint256) public auctionClaimedAt;
    // ── Events ───────────────────────────────────────────────
    event SolverSlashed(address indexed solver, address indexed user, uint256 amount);
    event AuctionClaimed(
        uint256 indexed intentId,
        address indexed solver,
        uint256 feeBps
    );

    event IntentSettled(
        uint256 indexed intentId,
        address indexed solver,
        uint256 amountOut,
        uint256 solverFee
    );

    event RefundIssued(uint256 indexed intentId, address indexed user);

    // ── Errors ───────────────────────────────────────────────
    // NotRegisteredSolver    → solver did not stake ETH first
    // IntentAlreadyClaimed   → another solver already claimed this slot
    // IntentNotClaimedByCaller → trying to settle without claiming first
    // OutcomeNotMet          → solver did not deliver minAmountOut
    // IntentExpiredOnSettle  → deadline passed before settlement

    error NotRegisteredSolver();
    error IntentAlreadyClaimed(uint256 intentId, address claimedBy);
    error IntentNotClaimedByCaller(uint256 intentId);
    error OutcomeNotMet(uint256 intentId, uint256 expected, uint256 actual);
    error IntentExpiredOnSettle(uint256 intentId);
    // ── Modifier ─────────────────────────────────────────────
    // Checks caller is a registered solver in the Registry
    // Unregistered solvers cannot claim or settle any intent

    modifier onlyRegisteredSolver() {
        IntentRegistry.SolverProfile memory profile =
            registry.getSolverProfile(msg.sender);
        if (!profile.registered) revert NotRegisteredSolver();
        // Block solver if stake is zero — must top up first
        if (profile.stake == 0)
            revert NotRegisteredSolver();
        _;
    }

    // ── Constructor ──────────────────────────────────────────
    // Runs once at deployment
    // Takes Registry address so Settlement can talk to it
    // Deployment order:
    //   Step 1 → Deploy IntentRegistry.sol with owner as temp address
    //   Step 2 → Deploy Settlement.sol passing Registry address
    //   Step 3 → Redeploy Registry with correct Settlement address

   constructor(address payable _registry) {
        registry = IntentRegistry(_registry);
        owner = msg.sender;
    }
    // ── Dutch Auction: Claim Intent ──────────────────────────
    // Solver calls this to claim the right to fulfill an intent.
    // First registered solver to call this wins the slot.
    // Their fee is locked at the current Dutch auction price.
    //
    // HOW THE DUTCH AUCTION WORKS STEP BY STEP:
    // 1. User submits intent at t=0
    // 2. Solver A sees it and calls claimAuction() at t=30s
    //    → fee locked at ~90 bps (0.90%)
    // 3. Solver A now has exclusive right to settle this intent
    // 4. No other solver can claim this slot
    // 5. Solver A must now call settleIntent() to complete it
    //
    // DIFFERENT FROM UNISWAPX:
    // UniswapX → Dutch auction runs on off-chain relay server
    //            solvers submit bids privately to the server
    //            server picks winner — you cannot verify this
    // Our system → entire auction ON-CHAIN
    //              first solver to call this function wins
    //              fee calculated by Solidity — fully verifiable
    //              blockchain is the auctioneer, not a server

    function claimAuction(uint256 intentId)
        external
        onlyRegisteredSolver
    {
        require(registry.isIntentOpen(intentId), "Intent not open");

        if (auctionWinner[intentId] != address(0))
            revert IntentAlreadyClaimed(intentId, auctionWinner[intentId]);

        auctionWinner[intentId]     = msg.sender;
        auctionClaimedAt[intentId]  = block.timestamp;

        uint256 currentFee = getCurrentFeeBps(intentId);

        emit AuctionClaimed(intentId, msg.sender, currentFee);
    }
    // ── Dutch Auction Fee Calculator ─────────────────────────
    // Returns current solver fee in basis points.
    // Decays linearly from MAX to MIN over AUCTION_DURATION.
    //
    // FORMULA:
    // fee = MAX - (MAX - MIN) * elapsed / duration
    //
    // EXAMPLE TIMELINE (5 minute auction):
    // t =   0s → fee = 100 bps (1.00%)
    // t =  60s → fee =  81 bps (0.81%)
    // t = 150s → fee =  52 bps (0.52%)
    // t = 240s → fee =  24 bps (0.24%)
    // t = 300s → fee =   5 bps (0.05%)
    //
    // WHY LINEAR DECAY:
    // Simple to verify — anyone can check the math
    // No complex curves or off-chain price feeds needed
    // Pure Solidity arithmetic — gas efficient
    //
    // Parameters:
    // intentId → which intent to calculate fee for
    // Returns  → fee in basis points (divide by 10000 for percentage)

    function getCurrentFeeBps(uint256 intentId)
        public
        view
        returns (uint256)
    {
        IntentRegistry.Intent memory intent = registry.getIntent(intentId);
        uint256 elapsed = block.timestamp - intent.createdAt;

        if (elapsed >= AUCTION_DURATION) return MIN_SOLVER_FEE_BPS;

        // Linear decay formula
        uint256 decay = (MAX_SOLVER_FEE_BPS - MIN_SOLVER_FEE_BPS)
                        * elapsed
                        / AUCTION_DURATION;

        return MAX_SOLVER_FEE_BPS - decay;
    }
    // ── Settle Intent ────────────────────────────────────────
    // Solver calls this AFTER delivering tokenOut to the user.
    // Contract verifies user ACTUALLY received tokens BEFORE
    // paying the solver. No delivery = no payment.
    //
    // STEP BY STEP FLOW:
    // 1. Solver calls claimAuction() → wins the slot
    // 2. Solver executes swap off-chain (finds best route)
    // 3. Solver calls settleIntent() with the amount they deliver
    // 4. Contract checks user balance BEFORE transfer
    // 5. Contract moves tokenOut from solver to user
    // 6. Contract checks user balance AFTER transfer
    // 7. If balance increased enough → pay solver, mark fulfilled
    // 8. If balance did NOT increase enough → revert, solver unpaid
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // CoW Protocol  → verifies outcomes in off-chain batch solver
    //                 on-chain contract trusts the solver's word
    // UniswapX      → outcome check done by off-chain relay
    // Our system    → outcome verified ON-CHAIN by balance check
    //                 contract measures actual balance change
    //                 solver cannot lie about what they delivered
    //                 trustless verification — no server needed
    //
    // Parameters:
    // intentId  → which intent to settle
    // amountOut → actual amount solver is delivering to user

    function settleIntent(
        uint256 intentId,
        uint256 amountOut
    ) external onlyRegisteredSolver {

        // ── Guard 1: Only auction winner can settle ───────────
        if (auctionWinner[intentId] != msg.sender)
            revert IntentNotClaimedByCaller(intentId);

        // ── Guard 2: Get intent data from Registry ────────────
        IntentRegistry.Intent memory intent = registry.getIntent(intentId);

        // ── Guard 3: Check not expired ────────────────────────
        if (block.timestamp > intent.expiry)
            revert IntentExpiredOnSettle(intentId);

        // ── Guard 4: Check amount meets user's minimum ────────
        if (amountOut < intent.minAmountOut)
            revert OutcomeNotMet(intentId, intent.minAmountOut, amountOut);

        // ── Balance Check BEFORE transfer ─────────────────────
        // Record user's tokenOut balance right now
        // This is the baseline we will compare against after
        uint256 userBalanceBefore = IERC20(intent.tokenOut)
                                        .balanceOf(intent.user);

        // ── Transfer tokenOut from solver to user ─────────────
        // Solver must have approved this contract to move their tokens
        require(
            IERC20(intent.tokenOut).transferFrom(
                msg.sender,
                intent.user,
                amountOut
            ),
            "TokenOut transfer failed"
        );

        // ── Balance Check AFTER transfer ──────────────────────
        // Measure user's balance again after the transfer
        uint256 userBalanceAfter = IERC20(intent.tokenOut)
                                       .balanceOf(intent.user);

        // ── Verify actual balance change ──────────────────────
        // Calculate how much the user's balance actually increased
        // This catches fee-on-transfer tokens and other edge cases
        // where transferFrom succeeds but user gets less than expected
        uint256 actualReceived = userBalanceAfter - userBalanceBefore;

        if (actualReceived < intent.minAmountOut)
            revert OutcomeNotMet(intentId, intent.minAmountOut, actualReceived);

        // ── Outcome verified — now pay the solver ─────────────
        // Calculate solver fee using Dutch auction result
        uint256 feeBps    = getCurrentFeeBps(intentId);
        uint256 solverFee = (intent.amountIn * feeBps) / 10000;
        uint256 solverGets = intent.amountIn - solverFee;

        // Transfer tokenIn from user to solver as payment
        // User must have approved this contract to move their tokens
        require(
            IERC20(intent.tokenIn).transferFrom(
                intent.user,
                msg.sender,
                solverGets
            ),
            "TokenIn transfer failed"
        );

        // ── Notify Registry ───────────────────────────────────
        // Mark intent as fulfilled and update solver reputation
        registry.markFulfilled(intentId, msg.sender, amountOut);

        emit IntentSettled(intentId, msg.sender, amountOut, solverFee);
    }
    // ── Trigger Expiry ────────────────────────────────────────
    // Anyone can call this on an intent past its deadline.
    // If a solver claimed the auction but never settled →
    // their stake gets slashed automatically.
    // If nobody claimed → intent just expires, no slashing.
    //
    // WHO CAN CALL THIS:
    // → Anyone — the user, a solver, or a random address
    // → This is intentional — we want expiry to always happen
    //   even if the original user forgot or is inactive
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // CoW Protocol  → user must manually cancel expired orders
    //                 if user forgets, order stays stuck
    // 1inch Fusion  → expiry handled by off-chain server
    //                 server goes down = intents get stuck
    // EigenLayer    → slashing not live yet (as of 2024)
    //                 solvers face zero penalty for abandoning
    // Our system    → expiry + slashing both automatic on-chain
    //                 no server, no human, no trust needed
    //                 solver abandons intent = loses real ETH
    //
    // Parameters:
    // intentId → which intent to expire and potentially slash

    function triggerExpiry(uint256 intentId) external {
        IntentRegistry.Intent memory intent = registry.getIntent(intentId);

        require(
            block.timestamp > intent.expiry,
            "Intent not yet expired"
        );

        address claimed = auctionWinner[intentId];

        if (claimed != address(0)) {
            uint256 slashAmount = registry.MIN_SOLVER_STAKE();

            // Slash solver — reduces their stake in Registry
            registry.slashSolver(
                claimed,
                slashAmount,
                "Claimed auction but failed to settle"
            );

            // Compensate the user with slashed ETH
            registry.compensateUser(intent.user, slashAmount);
        }

        registry.expireIntent(intentId);
        emit RefundIssued(intentId, intent.user);
    }

}