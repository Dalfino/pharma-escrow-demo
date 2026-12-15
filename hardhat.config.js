require("@nomicfoundation/hardhat-toolbox");

/**
 * Networks:
 *  - localhost:  npx hardhat node  (default demo network, no config needed)
 *  - sepolia:   env-driven. Copy .env.example to .env and set SEPOLIA_RPC_URL,
 *               SEPOLIA_PRIVATE_KEY (a funded testnet-only key). USDC address on
 *               Sepolia can be overridden with TOKEN_ADDRESS (defaults to Circle's
 *               official Sepolia USDC).
 */
require("dotenv").config();

const SEPOLIA_USDC = "0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238"; // Circle Sepolia USDC — verify on Sepoliascan

module.exports = {
  solidity: {
    version: "0.8.26",
    settings: {
      evmVersion: "cancun", // OpenZeppelin v5 uses mcopy (Cancun)
      optimizer: { enabled: true, runs: 800 }, // OZ P256 fallback needs the optimizer
    },
  },
  networks: {
    hardhat: {},
    sepolia: {
      url: process.env.SEPOLIA_RPC_URL || "",
      accounts: process.env.SEPOLIA_PRIVATE_KEY ? [process.env.SEPOLIA_PRIVATE_KEY] : [],
    },
  },
  sepoliaUSDC: SEPOLIA_USDC,
};
