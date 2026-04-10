import pkg from "hardhat";
const { ethers } = pkg;

async function main() {

  const [deployer, user] = await ethers.getSigners();

  console.log("─────────────────────────────────────────");
  console.log("Deploying IntentVault...");
  console.log("Deployer:", deployer.address);
  console.log("User:    ", user.address);
  console.log("─────────────────────────────────────────");

  // Step 1: Deploy Mock Tokens
  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const tokenIn   = await MockERC20.deploy("TokenA", "TKA");
  const tokenOut  = await MockERC20.deploy("TokenB", "TKB");
  await tokenIn.waitForDeployment();
  await tokenOut.waitForDeployment();
  console.log("TokenA deployed to:", await tokenIn.getAddress());
  console.log("TokenB deployed to:", await tokenOut.getAddress());

  // Step 2: Deploy Registry with deployer as temp settlement
  const Registry = await ethers.getContractFactory("IntentRegistry");
  registry = await Registry.deploy(deployer.address);
  await registry.waitForDeployment();
  console.log("Registry deployed to:", await registry.getAddress());

  // Step 3: Deploy Settlement pointing to Registry
  const Settlement = await ethers.getContractFactory("Settlement");
  const settlement = await Settlement.deploy(await registry.getAddress());
  await settlement.waitForDeployment();
  console.log("Settlement deployed to:", await settlement.getAddress());

  // Step 4: Link Registry to correct Settlement address
  await registry.setSettlement(await settlement.getAddress());
  console.log("Registry linked to Settlement");

  // Step 5: Mint tokens to user
  const amount = ethers.parseEther("1000");
  await tokenIn.mint(user.address, amount);
  console.log("Minted 1000 TKA to user:", user.address);

  console.log("─────────────────────────────────────────");
  console.log("Deployment complete!");
  console.log("");
  console.log("Addresses:");
  console.log("  TokenA:     ", await tokenIn.getAddress());
  console.log("  TokenB:     ", await tokenOut.getAddress());
  console.log("  Registry:   ", await registry.getAddress());
  console.log("  Settlement: ", await settlement.getAddress());
  console.log("─────────────────────────────────────────");
  console.log("");
  console.log("IMPORTANT: Update src/contracts.js with these addresses!");
}

let registry: any;

main()
  .then(() => process.exit(0))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });