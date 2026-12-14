const hre = require("hardhat");
const fs = require("fs");
const path = require("path");

/**
 * Deploys the full v0.5 stack and writes `deploy/latest.json` — the single
 * source of truth the Python simulator, the scripted agents and the dashboard
 * all read. No more copy-pasting contract addresses by hand.
 *
 * v0.4: the escrow constructor binds each panel sensor to its P-256 device
 * public key (ATECC608B stand-in) from devices.json — run scripts/gen_device_keys.py
 * first (demo.sh does this automatically).
 * v0.5: adds AgentEscrow (signed-mandate escrow) and ColdChainTripVerifier, the
 * adapter that lets a Verifier-mode mandate ride on the trip escrow above.
 *
 * Networks:
 *  - localhost (default demo): deploys MockUSDC, mints 10k USDC to the buyer.
 *  - sepolia: uses TOKEN_ADDRESS from .env (defaults to Circle's Sepolia USDC),
 *    deploys ComplianceCertificate + ColdChainEscrow. Requires a funded key.
 */
async function main() {
  const [buyer, seller, sensor1, sensor2, sensor3] = await hre.ethers.getSigners();
  const network = hre.network.name;
  const chainId = (await hre.ethers.provider.getNetwork()).chainId;

  const MIN_READINGS = 10;
  const MAX_TRIP_DURATION = 7 * 24 * 60 * 60; // 7 days cap on startTrip durations
  const PANEL = [sensor1.address, sensor2.address, sensor3.address];

  // ---- device public keys (one per sensor, same order) ----
  const devicesPath = path.join(__dirname, "..", "devices.json");
  if (!fs.existsSync(devicesPath)) {
    throw new Error("devices.json not found — run `python3 scripts/gen_device_keys.py` first");
  }
  const devicesJson = JSON.parse(fs.readFileSync(devicesPath, "utf8"));
  const devices = PANEL.map((addr, i) => ({
    sensor: addr,
    qx: "0x" + devicesJson.devices[i].qxHex,
    qy: "0x" + devicesJson.devices[i].qyHex,
  }));

  // ---- settlement token ----
  let tokenAddress = process.env.TOKEN_ADDRESS;
  let token;
  if (network === "localhost" || network === "hardhat") {
    token = await hre.ethers.getContractFactory("MockUSDC").then((f) =>
      f.deploy("Mock USDC", "USDC", 6));
    await token.waitForDeployment();
    tokenAddress = await token.getAddress();
    await token.mint(buyer.address, hre.ethers.parseUnits("10000", 6)); // demo faucet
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
  await cert.waitForDeployment();
  const certAddress = await cert.getAddress();

  const escrow = await hre.ethers.getContractFactory("ColdChainEscrow")
    .then((f) => f.deploy(tokenAddress, seller.address, PANEL, devices, certAddress, MIN_READINGS, MAX_TRIP_DURATION));
  await escrow.waitForDeployment();
  const escrowAddress = await escrow.getAddress();

  await cert.setMinter(escrowAddress);

  console.log("ComplianceCertificate deployed to:", certAddress);
  console.log("ColdChainEscrow deployed to:", escrowAddress);
  console.log("Buyer:", buyer.address, "| Seller:", seller.address);
  PANEL.forEach((p, i) => console.log(
    `  sensor ${i + 1}: ${p}  device 0x${devicesJson.devices[i].qxHex.slice(0, 16)}…`));

  // ---- v0.5: signed-mandate escrow + cold-chain verifier adapter ----
  // AgentEscrow is token-agnostic; the adapter lets a Verifier-mode mandate use
  // the trip escrow above as objective delivery proof (one trip settles one mandate).
  const agentEscrow = await hre.ethers.getContractFactory("AgentEscrow").then((f) => f.deploy());
  await agentEscrow.waitForDeployment();
  const agentEscrowAddress = await agentEscrow.getAddress();
  const tripVerifier = await hre.ethers.getContractFactory("ColdChainTripVerifier")
    .then((f) => f.deploy(agentEscrowAddress, escrowAddress));
  await tripVerifier.waitForDeployment();
  const tripVerifierAddress = await tripVerifier.getAddress();
  console.log("AgentEscrow deployed to:", agentEscrowAddress,
    `(v${await agentEscrow.VERSION()})`);
  console.log("ColdChainTripVerifier deployed to:", tripVerifierAddress);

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
      oracles: PANEL,
    },
    devices: devicesJson.devices.map((d) => ({ index: d.index, qxHex: d.qxHex, qyHex: d.qyHex })),
    contracts: {
      escrow: { address: escrowAddress, abi: JSON.parse(escrow.interface.formatJson()) },
      certificate: { address: certAddress, abi: JSON.parse(cert.interface.formatJson()) },
      token: { address: tokenAddress, abi: JSON.parse(tokenContract.interface.formatJson()) },
      agentEscrow: { address: agentEscrowAddress, abi: JSON.parse(agentEscrow.interface.formatJson()) },
      tripVerifier: { address: tripVerifierAddress, abi: JSON.parse(tripVerifier.interface.formatJson()) },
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
