//SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

//we store every intent on chain
//uniswapX stores intents in an off-chain relay server (private, you can't verify it)
contract IntentRegistry {
    enum IntentStatus{Open,Fulfilled,Expired,Cancelled}

    //In UniswapX, you set exact routing parameters — which pool, which path
    //Here the user only sets minAmountOut — the outcome, not the route
    //The solver figures out HOW to get there

    struct Intent {
        uint256 id; //unique number for this intent
        address user; // who submitted it (their wallet address)
        address tokenIn; // token the user is giving (e.g. ETH)
        address tokenOut; //token the user wants back (e.g. USDC)
        uint256 amountIn; //how much they are giving
        uint256 minAmountOut; //this is the intent — the minimum they will accept. They don't care HOW it happens, just that they get at least this much
        uint expiry; //deadline. If no solver fulfills by this time, user gets refunded
        IntentStatus status; //current state (Open/Fulfilled/Expired/Cancelled)
        address solver; //address of whoever fulfilled it (empty until then)
        uint256 createdAt; //imestamp when intent was submitted
    }
    //just like credit score of the solver everything is public on chain
    struct SolverProfile {
        uint256 fulfilled; // fulfilled — how many intents this solver successfully completed
        uint256 failed; //failed — how many times they won an auction but never delivered
        uint256 stake; //stake — how much ETH they deposited as collateral
        bool registered; //registered — whether they are an approved solver or not
    }
     // ── State Variables ──────────────────────────────────────

    uint256 public intentCount; //keeps track of how many intents exist
    uint256 public constant MIN_SOLVER_STAKE = 0.01 ether; //min eth a solver mucst lock up slashing collateral
    mapping(uint256 => Intent) public intents;// id to intent
    mapping(address => SolverProfile) public solvers; //solver wallet to profile
    mapping(address => uint256[]) public userIntents; //user to intent ids

    address public settlementContract; //only this address can mark intent as fulfilled
    address public owner; //the deployers address

    // ── Events ───────────────────────────────────────────────
    event SlashCompensation(address indexed user, uint256 amount);
    event IntentSubmitted(
        uint256 indexed intentId,
        address indexed user,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 expiry
    );

    event IntentFulfilled(
        uint256 indexed intentId,
        address indexed solver,
        uint256 amountOut,
        uint256 timestamp
    );

    event IntentExpired(uint256 indexed intentId, address indexed user);
    event IntentCancelled(uint256 indexed intentId, address indexed user);
    event SolverRegistered(address indexed solver, uint256 stake);
    event SolverSlashed(address indexed solver, uint256 amount, string reason);
    event SolverReputationUpdated(address indexed solver, uint256 fulfilled, uint256 failed);

    // ── Errors ───────────────────────────────────────────────

    error IntentNotFound(uint256 intentId);
    error IntentNotOpen(uint256 intentId, IntentStatus status);
    error IntentAlreadyExpired(uint256 intentId);
    error NotIntentOwner(address caller, address owner);
    error SolverNotRegistered(address solver);
    error InsufficientStake(uint256 provided, uint256 required);
    error OnlySettlementContract();
    error ExpiryTooShort(uint256 provided, uint256 minimum);
    error ZeroAddress();

    // ── Modifiers ────────────────────────────────────────────

    //only the Settlement contract can call this function. Prevents anyone else from marking intents as fulfilled
    modifier onlySettlement() {
        if (msg.sender != settlementContract) revert OnlySettlementContract();
        _;
    }
    // only the deployer can call this function
    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    //checks the intent ID is valid before doing anything with it. 
    //address(0) means empty/nonexistent
    modifier intentExists(uint256 id) {
        if (intents[id].user == address(0)) revert IntentNotFound(id);
        _;
    }

    // ── Constructor ──────────────────────────────────────────
    // Runs ONCE at deployment. Takes Settlement contract address as input.
    // Sets settlementContract (only address allowed to mark intents fulfilled).
    // Sets owner to deployer's wallet address.
    // Deployment order:
    //   Step 1 → Deploy Settlement.sol → copy its address
    //   Step 2 → Deploy IntentRegistry.sol → paste Settlement address here
    // Security: rejects zero address to prevent broken deployment.
    // _settlementContract → address of the Settlement.sol contract

    constructor(address _settlementContract) {
        if (_settlementContract == address(0)) revert ZeroAddress();
        settlementContract = _settlementContract;
        owner = msg.sender;
    }
    // ── Set Settlement Address ────────────────────────────────
    // Called once after deployment to set correct Settlement address.
    // Only owner can call this.

    function setSettlement(address _settlement) external onlyOwner {
        require(_settlement != address(0), "Zero address");
        settlementContract = _settlement;
    }
    // ── Solver Registration ──────────────────────────────────
    // Solvers must stake ETH before they can fulfill any intent.
    // Stake acts as slashing collateral — if solver wins auction
    // but never delivers, their stake is slashed (they lose money).
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // CoW Protocol → DAO manually approves solvers off-chain (private list)
    // 1inch Fusion → private whitelist, no public track record
    // Our system   → anyone can become a solver by staking ETH
    //                stake is locked on-chain, slashing is automatic
    //                no human approval needed — trustless by design
    //
    // msg.value → ETH sent with the transaction (the stake amount)
    // MIN_SOLVER_STAKE → minimum 0.01 ETH required to register

    function registerSolver() external payable {
        if (msg.value < MIN_SOLVER_STAKE)
            revert InsufficientStake(msg.value, MIN_SOLVER_STAKE);

        solvers[msg.sender].stake += msg.value;
        solvers[msg.sender].registered = true;

        emit SolverRegistered(msg.sender, msg.value);
    }
    // ── Intent Submission ────────────────────────────────────
    // User declares WHAT they want — not HOW to achieve it.
    // No routing, no gas estimation, no DEX selection needed.
    // Just: "I have X, I want at least Y back, by this deadline."
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // UniswapX   → intents stored in off-chain relay server (private)
    //              you cannot verify what was stored or when
    // CoW Protocol → order submitted to off-chain API first
    // Our system  → intent stored ON-CHAIN immediately
    //               full audit trail, zero server dependency
    //               anyone can verify what was submitted and when
    //
    // Parameters:
    // tokenIn       → token the user is giving (e.g. ETH address)
    // tokenOut      → token the user wants (e.g. USDC address)
    // amountIn      → how much they are giving
    // minAmountOut  → MINIMUM they will accept (this is the intent)
    // expirySeconds → how many seconds until intent expires
    //                 after expiry → auto refund triggered
    // Returns:
    // intentId      → unique ID of this intent on-chain

    function submitIntent(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 expirySeconds
    ) external returns (uint256 intentId) {
        if (tokenIn  == address(0)) revert ZeroAddress();
        if (tokenOut == address(0)) revert ZeroAddress();
        if (expirySeconds < 60)
            revert ExpiryTooShort(expirySeconds, 60);

        intentId = ++intentCount;

        intents[intentId] = Intent({
            id:           intentId,
            user:         msg.sender,
            tokenIn:      tokenIn,
            tokenOut:     tokenOut,
            amountIn:     amountIn,
            minAmountOut: minAmountOut,
            expiry:       block.timestamp + expirySeconds,
            status:       IntentStatus.Open,
            solver:       address(0),
            createdAt:    block.timestamp
        });

        userIntents[msg.sender].push(intentId);

        emit IntentSubmitted(
            intentId,
            msg.sender,
            tokenIn,
            tokenOut,
            amountIn,
            minAmountOut,
            block.timestamp + expirySeconds
        );
    }
    // ── Mark Intent Fulfilled ────────────────────────────────
    // Called ONLY by Settlement.sol after verifying the solver
    // actually delivered the promised output to the user.
    // Regular users or solvers cannot call this directly.
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // UniswapX/CoW  → settlement and registry are bundled together
    //                 harder to audit each layer independently
    // Our system    → Registry is pure record of truth
    //                 Settlement is the enforcement layer
    //                 two separate contracts = two separate audits
    //                 cleaner architecture, easier to verify
    //
    // Parameters:
    // intentId  → which intent was fulfilled
    // solver    → address of solver who fulfilled it
    // amountOut → actual amount delivered to user
    //
    // Security:
    // onlySettlement  → only Settlement.sol can call this
    // intentExists    → checks intent ID is valid
    // checks status   → must be Open (not already fulfilled)
    // checks expiry   → must not be past deadline

    function markFulfilled(
        uint256 intentId,
        address solver,
        uint256 amountOut
    ) external onlySettlement intentExists(intentId) {
        Intent storage intent = intents[intentId];

        if (intent.status != IntentStatus.Open)
            revert IntentNotOpen(intentId, intent.status);

        if (block.timestamp > intent.expiry)
            revert IntentAlreadyExpired(intentId);

        intent.status = IntentStatus.Fulfilled;
        intent.solver = solver;

        solvers[solver].fulfilled++;

        emit IntentFulfilled(intentId, solver, amountOut, block.timestamp);
        emit SolverReputationUpdated(
            solver,
            solvers[solver].fulfilled,
            solvers[solver].failed
        );
    }
    // ── Expire Intent ────────────────────────────────────────
    // Anyone can call this on an intent that has passed its deadline.
    // The blockchain enforces the expiry — no human needed.
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // CoW Protocol  → users must manually cancel expired orders
    //                 no automatic enforcement on-chain
    // 1inch Fusion  → expiry handled off-chain by their servers
    //                 if server is down, intent stays stuck
    // Our system    → expiry enforced BY THE BLOCKCHAIN ITSELF
    //                 anyone can trigger it — trustless, automatic
    //                 no server, no human, no trust needed
    //
    // Parameters:
    // intentId → which intent to expire
    //
    // Who can call this:
    // → Anyone (the user, a solver, or even a random person)
    // → This is intentional — we want expiry to always happen
    //   even if the user forgets to do it themselves

    function expireIntent(uint256 intentId)
        external
        intentExists(intentId)
    {
        Intent storage intent = intents[intentId];

        if (intent.status != IntentStatus.Open)
            revert IntentNotOpen(intentId, intent.status);

        if (block.timestamp <= intent.expiry)
            revert("Intent not yet expired");

        intent.status = IntentStatus.Expired;

        emit IntentExpired(intentId, intent.user);
    }
    // ── Slash Solver ─────────────────────────────────────────
    // Penalizes a solver who won an auction but never delivered.
    // Their staked ETH is reduced as punishment.
    // Called ONLY by Settlement.sol — never directly.
    //
    // DIFFERENT FROM PRODUCTION SYSTEMS:
    // EigenLayer    → slashing is proposed but NOT live yet (2024)
    //                 solvers face zero financial penalty for failure
    // CoW Protocol  → solver bond exists but slashing is manual
    //                 requires DAO vote to slash a solver
    // 1inch Fusion  → no public slashing mechanism at all
    // Our system    → slashing is AUTOMATIC and ON-CHAIN
    //                 no DAO vote, no human decision
    //                 solver misbehaves → stake reduced instantly
    //                 this is the feature NO production system
    //                 has cleanly implemented yet
    //
    // Parameters:
    // solver  → address of the solver being slashed
    // amount  → how much ETH to slash from their stake
    // reason  → human readable reason (stored in event forever)

    function slashSolver(
        address solver,
        uint256 amount,
        string calldata reason
    ) external onlySettlement {
        require(solvers[solver].stake >= amount, "Insufficient stake to slash");

        solvers[solver].stake -= amount;
        solvers[solver].failed++;

        emit SolverSlashed(solver, amount, reason);
        emit SolverReputationUpdated(
            solver,
            solvers[solver].fulfilled,
            solvers[solver].failed
        );
    }
    // ── Compensate User from Slashed Stake ───────────────────
    // Called by Settlement when a solver is slashed
    // Sends slashed ETH directly to the affected user
    // This makes slashing meaningful — user gets real compensation
    //
    // NOVEL FEATURE:
    // No production system compensates users from slashed stake
    // Our system gives slashed ETH directly to the harmed user

    function compensateUser(
        address user,
        uint256 amount
    ) external onlySettlement {
        require(address(this).balance >= amount, "Insufficient contract balance")
        ;
        (bool sent, ) = payable(user).call{value: amount}("");
        require(sent, "ETH transfer failed");

        emit SlashCompensation(user, amount);
    }
    // ── Cancel Intent ────────────────────────────────────────
    // User can cancel their own open intent at any time.
    // Only the original user can cancel their own intent.
    //
    // Parameters:
    // intentId → which intent to cancel
    //
    // Security:
    // intent.user != msg.sender → only owner of intent can cancel
    // status must be Open → cannot cancel already fulfilled intent

    function cancelIntent(uint256 intentId)
        external
        intentExists(intentId)
    {
        Intent storage intent = intents[intentId];

        if (intent.user != msg.sender)
            revert NotIntentOwner(msg.sender, intent.user);

        if (intent.status != IntentStatus.Open)
            revert IntentNotOpen(intentId, intent.status);

        intent.status = IntentStatus.Cancelled;

        emit IntentCancelled(intentId, msg.sender);
    }
    // ── View Functions ───────────────────────────────────────
    // Read-only functions — do not cost gas when called externally
    // Frontend and solver bot use these to read contract state
    //
    // getIntent        → get full details of one intent by ID
    // getUserIntents   → get all intent IDs submitted by a user
    // getSolverProfile → get reputation and stake of a solver
    // isIntentOpen     → quick check if intent is still fulfillable
    // getOpenIntents   → get a batch of currently open intents
    //                    solver bot calls this to find work

    function getIntent(uint256 id)
        external
        view
        returns (Intent memory)
    {
        return intents[id];
    }

    function getUserIntents(address user)
        external
        view
        returns (uint256[] memory)
    {
        return userIntents[user];
    }

    function getSolverProfile(address solver)
        external
        view
        returns (SolverProfile memory)
    {
        return solvers[solver];
    }

    function isIntentOpen(uint256 id)
        external
        view
        returns (bool)
    {
        return intents[id].status == IntentStatus.Open
            && block.timestamp <= intents[id].expiry;
    }

   function getOpenIntents(uint256 from, uint256 count)
        external
        view
        returns (Intent[] memory result)
    {
        result = new Intent[](count);
        uint256 found = 0;
        for (uint256 i = from; i <= intentCount && found < count; i++) {
            if (intents[i].status == IntentStatus.Open
                && block.timestamp <= intents[i].expiry) {
                result[found++] = intents[i];
            }
        }
    }

    // ── Receive ETH ──────────────────────────────────────────
    // Allows contract to hold ETH for user compensation
    // when solvers are slashed
    receive() external payable {}

}  // ← this is the final closing brace of the contract
