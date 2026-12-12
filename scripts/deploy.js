const hre = require("hardhat");
const fs = require("fs");
const path = require("path");

/**
 * Deploys the full v0.2 stack and writes `deploy/latest.json` — the single
 * source of truth the Python simulator and the dashboard both read. No more
 * copy-pasting contract addresses by hand.
 *
 * Networks:
 *  - localhost (default demo): deploys MockUSDC, mints 10k USDC to the buyer.
 *  - sepolia: uses TOKEN_ADDRESS from .env (defaults to Circle's Sepolia USDC),
 *    deploys ComplianceCertificate + ColdChainEscrow. Requires a funded key.
 */
async function main() {
  const [buyer, seller, oracle] = await hre.ethers.getSigners();
  const network = hre.network.name;
  const chainId = (await hre.ethers.provider.getNetwork()).chainId;

  const MIN_READINGS = 10;
  const MAX_TRIP_DURATION = 7 * 24 * 60 * 60; // 7 days cap on startTrip durations

  // ---- settlement token ----
  let tokenAddress = process.env.TOKEN_ADDRESS;
  let token;
  if (network === "localhost" || network === "hardhat") {
    token = await hre.ethers.getContractFactory("MockUSDC").then((f) => f.deploy("Mock USDC", "USDC", 6));
    await token.deployed();
    tokenAddress = token.address;
    await token.mint(buyer.address, hre.ethers.utils.parseUnits("10000", 6)); // demo faucet
    console.log("MockUSDC deployed:", tokenAddress, "(minted 10,000 USDC to buyer)");
  } else {
    if (!tokenAddress) {
      throw new Error("TOKEN_ADDRESS not set for network " + network);
    }
    console.log("Using existing USDC:", tokenAddress);
  }
  const tokenContract = await hre.ethers.getContractAt("MockUSDC", tokenAddress);

  // ---- certificate + escrow ----
  const cert = await hre.ethers.getContractFactory("ComplianceCertificate")
    .then((f) => f.deploy("https://pharma-escrow-demo.example/cert/"));
  await cert.deployed();

  const escrow = await hre.ethers.getContractFactory("ColdChainEscrow")
    .then((f) => f.deploy(tokenAddress, seller.address, oracle.address, cert.address, MIN_READINGS, MAX_TRIP_DURATION));
  await escrow.deployed();

  await cert.setMinter(escrow.address);

  console.log("ComplianceCertificate deployed to:", cert.address);
  console.log("ColdChainEscrow deployed to:", escrow.address);
  console.log("Buyer:", buyer.address, "| Seller:", seller.address, "| Oracle:", oracle.address);

  // ---- write the shared manifest ----
  const manifest = {
    network,
    chainId: chainId.toString(),
    deployedAt: new Date().toISOString(),
    minReadings: MIN_READINGS,
    maxTripDuration: MAX_TRIP_DURATION,
    accounts: {
      buyer: buyer.address,
      seller: seller.address,
      oracle: oracle.address,
    },
    contracts: {
      escrow: { address: escrow.address, abi: JSON.parse(escrow.interface.format(ethers.utils.FormatTypes.json)) },
      certificate: { address: cert.address, abi: JSON.parse(cert.interface.format(ethers.utils.FormatTypes.json)) },
      token: { address: tokenAddress, abi: JSON.parse(tokenContract.interface.format(ethers.utils.FormatTypes.json)) },
    },
  };
  const outDir = path.join(__dirname, "..", "deploy");
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(outDir, "latest.json"), JSON.stringify(manifest, null, 2));
  console.log("Manifest written to deploy/latest.json");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
