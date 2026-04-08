// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title  MockERC20
 * @notice Fake ERC20 token for local testing only.
 *         Anyone can mint freely — NOT for production.
 *         Used to simulate tokenIn and tokenOut in our tests.
 */
contract MockERC20 {

    // ── Token Metadata ───────────────────────────────────────
    string  public name;
    string  public symbol;
    uint8   public decimals = 18;
    uint256 public totalSupply;

    // ── Balances and Allowances ──────────────────────────────
    // balance    → how much each address holds
    // allowance  → how much one address is allowed to spend
    //              on behalf of another address
    //              example: Settlement contract spending user's tokens
    mapping(address => uint256)                     public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ── Events ───────────────────────────────────────────────
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ── Constructor ──────────────────────────────────────────
    // Sets token name and symbol at deployment
    // Example: MockERC20("TokenA", "TKA")
    constructor(string memory _name, string memory _symbol) {
        name   = _name;
        symbol = _symbol;
    }

    // ── Mint ─────────────────────────────────────────────────
    // Creates new tokens out of thin air
    // Only used in tests — not in production tokens
    // Example: mint(userAddress, 1000 ether) gives user 1000 tokens
    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply   += amount;
        emit Transfer(address(0), to, amount);
    }

    // ── Approve ──────────────────────────────────────────────
    // Allows another address to spend your tokens
    // User must call this before Settlement can move their tokenIn
    // Solver must call this before Settlement can move their tokenOut
    // Example: approve(settlementAddress, 1000 ether)
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    // ── Transfer ─────────────────────────────────────────────
    // Send tokens directly from your wallet to another address
    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "Insufficient balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to]         += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    // ── Transfer From ─────────────────────────────────────────
    // Spend tokens on behalf of another address
    // Settlement contract calls this to move tokens
    // Requires prior approval from the token owner
    // Example: Settlement calls transferFrom(user, solver, amount)
    //          to pay the solver using user's tokenIn
    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool) {
        require(balanceOf[from]             >= amount, "Insufficient balance");
        require(allowance[from][msg.sender] >= amount, "Insufficient allowance");
        allowance[from][msg.sender] -= amount;
        balanceOf[from]             -= amount;
        balanceOf[to]               += amount;
        emit Transfer(from, to, amount);
        return true;
    }

}