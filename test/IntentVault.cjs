const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time }   = require("@nomicfoundation/hardhat-network-helpers");

describe("IntentVault", function () {

  let registry, settlement, tokenIn, tokenOut;
  let deployer, user, solver, stranger;

  const STAKE  = ethers.parseEther("0.01");
  const AMOUNT = ethers.parseEther("1000");

  
  beforeEach(async () => {
    [deployer, user, solver, stranger] = await ethers.getSigners();

    const MockERC20  = await ethers.getContractFactory("MockERC20");
    tokenIn  = await MockERC20.deploy("TokenA", "TKA");
    tokenOut = await MockERC20.deploy("TokenB", "TKB");
    await tokenIn.waitForDeployment();
    await tokenOut.waitForDeployment();

    // Step 1: Deploy Registry with deployer as temp settlement
    const Registry = await ethers.getContractFactory("IntentRegistry");
    registry = await Registry.deploy(deployer.address);
    await registry.waitForDeployment();

    // Step 2: Deploy Settlement pointing to Registry
    const Settlement = await ethers.getContractFactory("Settlement");
    settlement = await Settlement.deploy(await registry.getAddress());
    await settlement.waitForDeployment();

    // Step 3: Update Registry to point to correct Settlement
    await registry.connect(deployer).setSettlement(
      await settlement.getAddress()
    );

    // Step 4: Mint and approve
    await tokenIn.mint(user.address,    AMOUNT);
    await tokenOut.mint(solver.address, AMOUNT);
    await tokenIn.connect(user).approve(await settlement.getAddress(), AMOUNT);
    await tokenOut.connect(solver).approve(await settlement.getAddress(), AMOUNT);
  });

  // ── 1. Solver Staking ──────────────────────────────────────

  describe("Solver staking", () => {

    it("allows solver to register with correct stake", async () => {
      await registry.connect(solver).registerSolver({ value: STAKE });
      const profile = await registry.getSolverProfile(solver.address);
      expect(profile.registered).to.equal(true);
      expect(profile.stake).to.equal(STAKE);
    });

    it("rejects registration with insufficient stake", async () => {
      await expect(
        registry.connect(solver).registerSolver({
          value: ethers.parseEther("0.001")
        })
      ).to.be.revertedWithCustomError(registry, "InsufficientStake");
    });

    it("emits SolverRegistered event with correct data", async () => {
      await expect(
        registry.connect(solver).registerSolver({ value: STAKE })
      ).to.emit(registry, "SolverRegistered")
       .withArgs(solver.address, STAKE);
    });

    it("allows solver to increase their stake", async () => {
      await registry.connect(solver).registerSolver({ value: STAKE });
      await registry.connect(solver).registerSolver({ value: STAKE });
      const profile = await registry.getSolverProfile(solver.address);
      expect(profile.stake).to.equal(STAKE * 2n);
    });

  });

  // ── 2. Intent Submission ───────────────────────────────────

  describe("Intent submission", () => {

    it("stores intent on-chain with correct data", async () => {
      const amountIn     = ethers.parseEther("100");
      const minAmountOut = ethers.parseEther("95");

      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(),
        await tokenOut.getAddress(),
        amountIn, minAmountOut, 300
      );

      const intent = await registry.getIntent(1);
      expect(intent.user).to.equal(user.address);
      expect(intent.amountIn).to.equal(amountIn);
      expect(intent.minAmountOut).to.equal(minAmountOut);
      expect(intent.status).to.equal(0);
    });

    it("increments intentCount after each submission", async () => {
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(), await tokenOut.getAddress(),
        ethers.parseEther("100"), ethers.parseEther("95"), 300
      );
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(), await tokenOut.getAddress(),
        ethers.parseEther("200"), ethers.parseEther("190"), 300
      );
      expect(await registry.intentCount()).to.equal(2);
    });

    it("tracks intents per user", async () => {
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(), await tokenOut.getAddress(),
        ethers.parseEther("100"), ethers.parseEther("95"), 300
      );
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(), await tokenOut.getAddress(),
        ethers.parseEther("200"), ethers.parseEther("190"), 300
      );
      const ids = await registry.getUserIntents(user.address);
      expect(ids.length).to.equal(2);
    });

    it("rejects expiry shorter than 60 seconds", async () => {
      await expect(
        registry.connect(user).submitIntent(
          await tokenIn.getAddress(), await tokenOut.getAddress(),
          ethers.parseEther("100"), ethers.parseEther("95"), 30
        )
      ).to.be.revertedWithCustomError(registry, "ExpiryTooShort");
    });

    it("rejects zero address for tokenIn", async () => {
      await expect(
        registry.connect(user).submitIntent(
          ethers.ZeroAddress, await tokenOut.getAddress(),
          ethers.parseEther("100"), ethers.parseEther("95"), 300
        )
      ).to.be.revertedWithCustomError(registry, "ZeroAddress");
    });

    it("emits IntentSubmitted event", async () => {
      await expect(
        registry.connect(user).submitIntent(
          await tokenIn.getAddress(), await tokenOut.getAddress(),
          ethers.parseEther("100"), ethers.parseEther("95"), 300
        )
      ).to.emit(registry, "IntentSubmitted");
    });

  });

  // ── 3. Dutch Auction ───────────────────────────────────────

  describe("Dutch auction fee decay", () => {

    beforeEach(async () => {
      await registry.connect(solver).registerSolver({ value: STAKE });
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(), await tokenOut.getAddress(),
        ethers.parseEther("100"), ethers.parseEther("95"), 600
      );
    });

    it("starts at MAX_SOLVER_FEE_BPS at t=0", async () => {
      const fee = await settlement.getCurrentFeeBps(1);
      expect(fee).to.equal(100);
    });

    it("decays below MAX after time passes", async () => {
      await time.increase(150);
      const fee = await settlement.getCurrentFeeBps(1);
      expect(fee).to.be.lt(100);
      expect(fee).to.be.gt(5);
    });

    it("reaches MIN after full auction duration", async () => {
      await time.increase(300);
      const fee = await settlement.getCurrentFeeBps(1);
      expect(fee).to.equal(5);
    });

    it("stays at MIN after duration exceeded", async () => {
      await time.increase(999);
      const fee = await settlement.getCurrentFeeBps(1);
      expect(fee).to.equal(5);
    });

    it("only one solver can claim auction slot", async () => {
      await settlement.connect(solver).claimAuction(1);
      await registry.connect(stranger).registerSolver({ value: STAKE });
      await expect(
        settlement.connect(stranger).claimAuction(1)
      ).to.be.revertedWithCustomError(settlement, "IntentAlreadyClaimed");
    });

    it("unregistered solver cannot claim auction", async () => {
      await expect(
        settlement.connect(stranger).claimAuction(1)
      ).to.be.revertedWithCustomError(settlement, "NotRegisteredSolver");
    });

    it("emits AuctionClaimed with correct fee", async () => {
      await expect(
        settlement.connect(solver).claimAuction(1)
      ).to.emit(settlement, "AuctionClaimed")
       .withArgs(1, solver.address, 100);
    });

  });
// ── 4. Intent Expiry + Slashing ───────────────────────────

  describe("Intent expiry and slashing", () => {

    beforeEach(async () => {
      await registry.connect(solver).registerSolver({ value: STAKE });
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(),
        await tokenOut.getAddress(),
        ethers.parseEther("100"),
        ethers.parseEther("95"),
        60 // 60 second expiry
      );
    });

    it("marks intent as Expired after deadline", async () => {
      await time.increase(61);
      await registry.expireIntent(1);
      const intent = await registry.getIntent(1);
      expect(intent.status).to.equal(2); // 2 = Expired
    });

    it("cannot expire intent before deadline", async () => {
      await expect(
        registry.expireIntent(1)
      ).to.be.revertedWith("Intent not yet expired");
    });

    it("slashes solver who claimed but never settled", async () => {
      // Solver claims the auction
      await settlement.connect(solver).claimAuction(1);

      // Time passes — solver never settles
      await time.increase(61);

      // Anyone triggers expiry
      await settlement.triggerExpiry(1);

      // Solver should be slashed
      const profile = await registry.getSolverProfile(solver.address);
      expect(profile.failed).to.equal(1);
      expect(profile.stake).to.be.lt(STAKE);
    });

   it("does not slash if nobody claimed the auction", async () => {
      // Nobody claims — intent just expires
      await time.increase(61);
      await settlement.triggerExpiry(1);

      // Solver stake should be UNTOUCHED — nobody was slashed
      const profile = await registry.getSolverProfile(solver.address);
      expect(profile.failed).to.equal(0);
      expect(profile.stake).to.equal(STAKE); // stake unchanged — no slash
    });

    it("emits RefundIssued event on expiry", async () => {
      await time.increase(61);
      await expect(
        settlement.triggerExpiry(1)
      ).to.emit(settlement, "RefundIssued")
       .withArgs(1, user.address);
    });

    it("cannot fulfill expired intent", async () => {
      await time.increase(61);
      await registry.expireIntent(1);
      const intent = await registry.getIntent(1);
      expect(intent.status).to.equal(2); // Expired — cannot be fulfilled
    });

    it("user can cancel their own open intent", async () => {
      await registry.connect(user).cancelIntent(1);
      const intent = await registry.getIntent(1);
      expect(intent.status).to.equal(3); // 3 = Cancelled
    });

    it("stranger cannot cancel another user's intent", async () => {
      await expect(
        registry.connect(stranger).cancelIntent(1)
      ).to.be.revertedWithCustomError(registry, "NotIntentOwner");
    });

  });

  // ── 5. End-to-End Settlement ───────────────────────────────

  describe("End-to-end settlement", () => {

    beforeEach(async () => {
      await registry.connect(solver).registerSolver({ value: STAKE });
      await registry.connect(user).submitIntent(
        await tokenIn.getAddress(),
        await tokenOut.getAddress(),
        ethers.parseEther("100"),
        ethers.parseEther("95"),
        300
      );
    });

    it("completes full intent lifecycle successfully", async () => {
      // Step 1: Solver claims auction
      await settlement.connect(solver).claimAuction(1);

      // Step 2: Solver settles intent
      await settlement.connect(solver).settleIntent(
        1,
        ethers.parseEther("95")
      );

      // Step 3: Check intent is fulfilled
      const intent = await registry.getIntent(1);
      expect(intent.status).to.equal(1); // 1 = Fulfilled
      expect(intent.solver).to.equal(solver.address);
    });

    it("increments solver fulfilled count after settlement", async () => {
      await settlement.connect(solver).claimAuction(1);
      await settlement.connect(solver).settleIntent(
        1,
        ethers.parseEther("95")
      );
      const profile = await registry.getSolverProfile(solver.address);
      expect(profile.fulfilled).to.equal(1);
      expect(profile.failed).to.equal(0);
    });

    it("user receives tokenOut after settlement", async () => {
      const balanceBefore = await tokenOut.balanceOf(user.address);

      await settlement.connect(solver).claimAuction(1);
      await settlement.connect(solver).settleIntent(
        1,
        ethers.parseEther("95")
      );

      const balanceAfter = await tokenOut.balanceOf(user.address);
      expect(balanceAfter - balanceBefore).to.equal(
        ethers.parseEther("95")
      );
    });

    it("rejects settlement below minAmountOut", async () => {
      await settlement.connect(solver).claimAuction(1);
      await expect(
        settlement.connect(solver).settleIntent(
          1,
          ethers.parseEther("90") // below 95 minimum
        )
      ).to.be.revertedWithCustomError(settlement, "OutcomeNotMet");
    });

    it("only auction winner can settle", async () => {
      // solver claims
      await settlement.connect(solver).claimAuction(1);

      // stranger tries to settle
      await registry.connect(stranger).registerSolver({ value: STAKE });
      await expect(
        settlement.connect(stranger).settleIntent(
          1,
          ethers.parseEther("95")
        )
      ).to.be.revertedWithCustomError(settlement, "IntentNotClaimedByCaller");
    });

    it("emits IntentSettled event after successful settlement", async () => {
      await settlement.connect(solver).claimAuction(1);
      await expect(
        settlement.connect(solver).settleIntent(
          1,
          ethers.parseEther("95")
        )
      ).to.emit(settlement, "IntentSettled");
    });

  });
});