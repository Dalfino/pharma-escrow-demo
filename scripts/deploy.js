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
 *  - sepolia: deploys the same stack for real. Accounts come from a generated
 *    keyset (deploy/testnet-keys.json, gitignored — created once, reused after);
 *    the funded SEPOLIA_PRIVATE_KEY from .env is the deployer and tops the
 *    agent/sensor accounts up with gas money. Settlement token defaults to a
 *    clearly-labeled MockUSDC (deployer-minted demo token); set TOKEN_ADDRESS
 *    to settle in real USDC instead. Re-run reuses deploy/latest.json unless
 *    REDEPLOY=1.
 */
const KEYSET_PATH = path.join(__dirname, "..", "deploy", "testnet-keys.json");
const DEVICES_PATH = path.join(__dirname, "..", "devices.json");
const FUND_ETH = process.env.FUND_ETH || "0.15"; // gas money per testnet account
// why 0.15: a recordTemperature costs ~0.9M gas (solidity P256 fallback — no
// precompile on Ethereum), x 4 readings per sensor; at 30 gwei that is ~0.11 ETH
// per sensor, plus the agent scenario txs. Mine/bridge at least 1 SepETH total.

function ensureKeyset() {
  if (fs.existsSync(KEYSET_PATH)) return JSON.parse(fs.readFileSync(KEYSET_PATH, "utf8"));
  const names = ["buyer", "seller", "sensor1", "sensor2", "sensor3", "relay"];
  const accounts = {};
  for (const n of names) {
    const w = hre.ethers.Wallet.createRandom();
    accounts[n] = { address: w.address, privateKey: w.privateKey };
  }
  delete accounts.relay.privateKey; // the MITM only eth_calls — never signs, never funds
  const ks = { generatedAt: new Date().toISOString(), chainId: null, accounts };
  fs.mkdirSync(path.dirname(KEYSET_PATH), { recursive: true });
  fs.writeFileSync(KEYSET_PATH, JSON.stringify(ks, null, 2));
  console.log("Generated fresh agent keyset:", path.relative(process.cwd(), KEYSET_PATH));
  return ks;
}

async function main() {
  const network = hre.network.name;
  const chainId = (await hre.ethers.provider.getNetwork()).chainId;

  // idempotence: a re-run on the same chain reuses the live deployment
  const manifestPath = path.join(__dirname, "..", "deploy", "latest.json");
  if (network === "sepolia" && fs.existsSync(manifestPath) && process.env.REDEPLOY !== "1") {
    const prev = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
    if (prev.network === "sepolia" && prev.chainId === chainId.toString()) {
      // the live escrow binds the P-256 keys and accounts that existed AT DEPLOY —
      // a regenerated devices.json or keyset would sign readings/mandates the
      // chain rejects (BadDeviceSignature / InvalidMandateSignature)
      const eq = (a, b) => JSON.stringify((a || []).map(String).map(s => s.toLowerCase()))
                        === JSON.stringify((b || []).map(String).map(s => s.toLowerCase()));
      if (!fs.existsSync(DEVICES_PATH)) {
        throw new Error(`devices.json is missing but the live deployment (deployed ${prev.deployedAt}) bound keys from it — restore devices.json (snapshot: deploy/devices.snapshot.json) or set REDEPLOY=1`);
      }
      const regen = JSON.parse(fs.readFileSync(DEVICES_PATH, "utf8")).devices.map(d => d.qxHex);
      if (!eq(regen, prev.devices.map(d => d.qxHex))) {
        throw new Error("devices.json keys differ from the keys bound in the live deployment — restore the original devices.json or set REDEPLOY=1 (redeploys and re-binds everything)");
      }
      if (fs.existsSync(KEYSET_PATH)) {
        const ks = JSON.parse(fs.readFileSync(KEYSET_PATH, "utf8"));
        const drift = ["buyer", "seller"].filter(n => prev.accounts[n].toLowerCase() !== ks.accounts[n].address.toLowerCase());
        if (drift.length) {
          throw new Error(`testnet-keys.json ${drift.join("/")} address differ(s) from the live deployment — restore the original keyset or set REDEPLOY=1`);
        }
      }
      console.log(`Reusing live sepolia deployment (chain ${prev.chainId}, deployed ${prev.deployedAt}) — REDEPLOY=1 to force a fresh one`);
      return;
    }
  }

  const [deployer] = await hre.ethers.getSigners();

  // publicnode-style load balancers occasionally serve a stale nonce or a fee
  // estimate under the current base fee — the node then rejects the follow-up
  // send with "replacement transaction underpriced". Retry with fresh state;
  // every rejected send costs nothing (it never entered the mempool), and a
  // higher-fee resend with the same nonce replaces a stuck one cleanly.
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const retriable = (e) =>
    /replacement|underpriced|nonce|429|rate limit|timeout|too many/i
      .test(String(e?.error?.message || e?.reason || e?.message || e));
  async function deployRobust(factory, ...args) {
    for (let i = 1; i <= 4; i++) {
      try {
        // BOTH the send and the wait belong inside the retry: a load-balanced
        // RPC can reject the send outright (stale nonce view → "replacement
        // underpriced"). A rejected send never entered the mempool, so the
        // retry is free; a mined-but-unreturned deploy just orphans one
        // contract — only the returned one is recorded.
        const c = await factory.deploy(...args);
        await c.waitForDeployment();
        return c;
      } catch (e) {
        if (i === 4 || !retriable(e)) throw e;
        console.log(`  [deploy ] RPC hiccup (${String(e?.message || e).slice(0, 70)}) — retry ${i}/4`);
        await sleep(4000);
      }
    }
  }
  async function sendRobust(to, value) {
    for (let i = 1; i <= 4; i++) {
      try {
        const tx = await deployer.sendTransaction({ to, value });
        await tx.wait();
        return tx;
      } catch (e) {
        if (i === 4 || !retriable(e)) throw e;
        console.log(`  [fund   ] RPC hiccup (${String(e?.message || e).slice(0, 70)}) — retry ${i}/4`);
        await sleep(4000);
      }
    }
  }
  let buyer, seller, sensor1, sensor2, sensor3;
  let keyset = null; // sepolia agent keyset — the buyer's wallet deploys the trip escrow

  if (network === "sepolia") {
    const ks = ensureKeyset();
    keyset = ks;
    if (ks.chainId !== chainId.toString()) {
      ks.chainId = chainId.toString();
      fs.writeFileSync(KEYSET_PATH, JSON.stringify(ks, null, 2));
    }
    ({ buyer, seller, sensor1, sensor2, sensor3 } = Object.fromEntries(
      Object.entries(ks.accounts).map(([n, a]) => [n, { address: a.address }])));
    // gas money for the accounts that send transactions (relay only eth_calls)
    const fundWei = hre.ethers.parseEther(FUND_ETH);
    for (const [name, acct] of Object.entries(ks.accounts)) {
      if (!acct.privateKey) continue;
      const bal = await hre.ethers.provider.getBalance(acct.address);
      if (bal < fundWei / 10n) {
        const tx = await sendRobust(acct.address, fundWei);
        console.log(`Funded ${name} (${acct.address}) with ${FUND_ETH} ETH: ${tx.hash}`);
      }
    }
  } else {
    [buyer, seller, sensor1, sensor2, sensor3] = await hre.ethers.getSigners();
  }

  const MIN_READINGS = 10;
  const MAX_TRIP_DURATION = 7 * 24 * 60 * 60; // 7 days cap on startTrip durations
  const PANEL = [sensor1.address, sensor2.address, sensor3.address];

  // ---- device public keys (one per sensor, same order) ----
  const devicesPath = DEVICES_PATH;
  if (!fs.existsSync(devicesPath)) {
    throw new Error("devices.json not found — run `python3 scripts/gen_device_keys.py` first");
  }
  const devicesJson = JSON.parse(fs.readFileSync(devicesPath, "utf8"));
  const devices = PANEL.map((addr, i) => ({
    sensor: addr,
    qx: "0x" + devicesJson.devices[i].qxHex,
    qy: "0x" + devicesJson.devices[i].qyHex,
  }));

  // recoverable deployment artifacts: devices.json is gitignored and its keys
  // are now bound on-chain — snapshot it next to the manifest
  fs.copyFileSync(DEVICES_PATH, path.join(__dirname, "..", "deploy", "devices.snapshot.json"));

  // ---- settlement token ----
  let tokenAddress = process.env.TOKEN_ADDRESS;
  let token;
  let tokenKind;
  if (network === "localhost" || network === "hardhat") {
    token = await hre.ethers.getContractFactory("MockUSDC").then((f) =>
      deployRobust(f, "Mock USDC", "USDC", 6));
    await token.waitForDeployment();
    tokenAddress = await token.getAddress();
    await token.mint(buyer.address, hre.ethers.parseUnits("10000", 6)); // demo faucet
    tokenKind = "mock";
    console.log("MockUSDC deployed:", tokenAddress, "(minted 10,000 USDC to buyer)");
  } else if (network === "sepolia" && !tokenAddress) {
    // demo token: publicly mintable, clearly labeled — a real-network run
    // without an already-funded USDC balance. Set TOKEN_ADDRESS for real USDC.
    // TOKEN_KIND=x402 picks the EIP-3009 rail (x402 "exact" scheme settlement).
    if (process.env.TOKEN_KIND === "x402") {
      token = await hre.ethers.getContractFactory("X402Token").then((f) =>
        deployRobust(f, "Demo xUSDC (pharma-escrow x402)", "xUSDC", 6));
      await token.waitForDeployment();
      tokenAddress = await token.getAddress();
      tokenKind = "x402";
    } else {
      token = await hre.ethers.getContractFactory("MockUSDC").then((f) =>
        deployRobust(f, "Demo USDC (pharma-escrow demo)", "mUSDC", 6));
      await token.waitForDeployment();
      tokenAddress = await token.getAddress();
      tokenKind = "mock";
    }
    await token.mint(buyer.address, hre.ethers.parseUnits("10000", 6));
    console.log(`Token (${tokenKind}) deployed: ${tokenAddress} (minted 10,000 ${tokenKind === "x402" ? "xUSDC" : "mUSDC"} to buyer)`);
  } else {
    if (!tokenAddress) {
      throw new Error("TOKEN_ADDRESS not set for network " + network);
    }
    tokenKind = process.env.TOKEN_KIND || "usdc";
    console.log("Using existing token:", tokenAddress, `(${tokenKind})`);
  }
  const tokenContract = await hre.ethers.getContractAt("MockUSDC", tokenAddress);

  // ---- certificate + escrow ----
  const CERT_BASE_URI = process.env.CERT_BASE_URI || "https://pharma-escrow-demo.example/cert/";
  if (CERT_BASE_URI.includes(".example")) {
    console.log("NOTE: certificate metadata base URI is a placeholder — set CERT_BASE_URI for a live chain");
  }
  const cert = await hre.ethers.getContractFactory("ComplianceCertificate")
    .then((f) => deployRobust(f, CERT_BASE_URI));
  await cert.waitForDeployment();
  const certAddress = await cert.getAddress();

  // ColdChainEscrow.buyer is the constructor sender: on a real network the
  // BUYER's wallet deploys it (the funded deployer only pays for the rest).
  const escrowSender = keyset
    ? new hre.ethers.Wallet(keyset.accounts.buyer.privateKey, hre.ethers.provider)
    : buyer;
  const escrow = await hre.ethers.getContractFactory("ColdChainEscrow")
    .then((f) => deployRobust(f.connect(escrowSender), tokenAddress, seller.address, PANEL,
      devices, certAddress, MIN_READINGS, MAX_TRIP_DURATION));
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
  const agentEscrow = await hre.ethers.getContractFactory("AgentEscrow").then((f) => deployRobust(f));
  await agentEscrow.waitForDeployment();
  const agentEscrowAddress = await agentEscrow.getAddress();
  const tripVerifier = await hre.ethers.getContractFactory("ColdChainTripVerifier")
    .then((f) => deployRobust(f, agentEscrowAddress, escrowAddress));
  await tripVerifier.waitForDeployment();
  const tripVerifierAddress = await tripVerifier.getAddress();
  console.log("AgentEscrow deployed to:", agentEscrowAddress,
    `(v${await agentEscrow.VERSION()})`);
  console.log("ColdChainTripVerifier deployed to:", tripVerifierAddress);

  // ---- write the shared manifest ----
  const creatorTx = (c) => c.deploymentTransaction()?.hash || null;
  const manifest = {
    network,
    chainId: chainId.toString(),
    tokenKind,
    deployedAt: new Date().toISOString(),
    minReadings: MIN_READINGS,
    maxTripDuration: MAX_TRIP_DURATION,
    accounts: {
      buyer: buyer.address,
      seller: seller.address,
      oracles: PANEL,
      relay: process.env.RELAY_ADDRESS || undefined,
    },
    devices: devicesJson.devices.map((d) => ({ index: d.index, qxHex: d.qxHex, qyHex: d.qyHex })),
    contracts: {
      escrow: { address: escrowAddress, creatorTx: creatorTx(escrow), abi: JSON.parse(escrow.interface.formatJson()) },
      certificate: { address: certAddress, creatorTx: creatorTx(cert), abi: JSON.parse(cert.interface.formatJson()) },
      token: { address: tokenAddress, creatorTx: token ? creatorTx(token) : null, abi: JSON.parse(tokenContract.interface.formatJson()) },
      agentEscrow: { address: agentEscrowAddress, creatorTx: creatorTx(agentEscrow), abi: JSON.parse(agentEscrow.interface.formatJson()) },
      tripVerifier: { address: tripVerifierAddress, creatorTx: creatorTx(tripVerifier), abi: JSON.parse(tripVerifier.interface.formatJson()) },
    },
  };
  // on sepolia the keyset carries the relay address (no key — it only eth_calls)
  if (network === "sepolia") {
    const ks = JSON.parse(fs.readFileSync(KEYSET_PATH, "utf8"));
    manifest.accounts.relay = ks.accounts.relay.address;
  }
  const outDir = path.join(__dirname, "..", "deploy");
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(outDir, "latest.json"), JSON.stringify(manifest, null, 2));
  console.log("Manifest written to deploy/latest.json");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
