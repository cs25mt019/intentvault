# IntentVault — ERC-7521 Intent-Based DeFi DApp

## Setup

### 1. Install dependencies
npm install

### 2. Start local blockchain
npx hardhat node

### 3. Deploy contracts (new terminal)
npx hardhat run scripts/deploy.ts --network localhost

### 4. Copy addresses to UI
Update intentvault-ui/src/contracts.js with printed addresses

### 5. Run tests
npx hardhat test

## UI Setup
cd ../intentvault-ui
npm install
npm run dev

## MetaMask Setup
- Network: HardHat Local
- RPC URL: http://127.0.0.1:8545
- Chain ID: 31337
- Import private keys from hardhat node output