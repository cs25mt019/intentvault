import pkg from "hardhat";
const { ethers } = pkg;

async function main() {

  const [deployer, user, solver] = await ethers.getSigners();

  console.log("─────────────────────────────────────────");
  console.log("Deploying IntentVault...");
  console.log("Deployer:", deployer.address);
  console.log("User:    ", user.address);
  console.log("Solver:  ", solver.address);
  console.log("─────────────────────────────────────────");

  // Step 1: Deploy Mock Tokens
  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const tokenIn   = await MockERC20.deploy("TokenA", "TKA");
  const tokenOut  = await MockERC20.deploy("TokenB", "TKB");
  await tokenIn.waitForDeployment();
  await tokenOut.waitForDeployment();
  console.log("TokenA deployed to:", await tokenIn.getAddress());
  console.log("TokenB deployed to:", await tokenOut.getAddress());

  // Step 2: Deploy Registry with deployer as temp settlement address
  const Registry    = await ethers.getContractFactory("IntentRegistry");
  const tempRegistry = await Registry.deploy(deployer.address);
  await tempRegistry.waitForDeployment();
  console.log("Registry (temp) deployed to:", await tempRegistry.getAddress());

  // Step 3: Deploy Settlement pointing to temp Registry
  const Settlement = await ethers.getContractFactory("Settlement");
  const settlement = await Settlement.deploy(await tempRegistry.getAddress());
  await settlement.waitForDeployment();
  console.log("Settlement deployed to:", await settlement.getAddress());

  // Step 4: Redeploy Registry with correct Settlement address
  const registry = await Registry.deploy(await settlement.getAddress());
  await registry.waitForDeployment();
  console.log("Registry (final) deployed to:", await registry.getAddress());

  console.log("─────────────────────────────────────────");

  // Step 5: Mint tokens to test accounts
  const amount = ethers.parseEther("1000");
  await tokenIn.mint(user.address, amount);
  await tokenOut.mint(solver.address, amount);
  console.log("Minted 1000 TKA to user");
  console.log("Minted 1000 TKB to solver");

  // Step 6: Register solver with stake
  const stake = ethers.parseEther("0.01");
  await registry.connect(solver).registerSolver({ value: stake });
  console.log("Solver registered with 0.01 ETH stake");

  // Step 7: Approve Settlement to move tokens
  await tokenIn.connect(user).approve(await settlement.getAddress(), amount);
  await tokenOut.connect(solver).approve(await settlement.getAddress(), amount);
  console.log("User approved Settlement for TokenA");
  console.log("Solver approved Settlement for TokenB");

  console.log("─────────────────────────────────────────");
  console.log("Deployment complete!");
  console.log("");
  console.log("Addresses:");
  console.log("  TokenA:     ", await tokenIn.getAddress());
  console.log("  TokenB:     ", await tokenOut.getAddress());
  console.log("  Registry:   ", await registry.getAddress());
  console.log("  Settlement: ", await settlement.getAddress());
  console.log("─────────────────────────────────────────");
}

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });