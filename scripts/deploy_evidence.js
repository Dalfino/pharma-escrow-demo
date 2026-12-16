#!/usr/bin/env node
/* Deploy EvidenceMerkle (the selective-disclosure registry) — standalone so it
 * can be added to a LIVE v0.7 stack without redeploying the escrow suite.
 * Idempotent: if latest.json already has an evidence address, reuse it.
 * Writes contracts.evidence into deploy/latest.json. */
const fs = require("fs");
const hre = require("hardhat");

const MANIFEST = "deploy/latest.json";

async function main() {
  const manifest = fs.existsSync(MANIFEST)
    ? JSON.parse(fs.readFileSync(MANIFEST, "utf8"))
    : { contracts: {} };
  manifest.contracts = manifest.contracts || {};

  if (manifest.contracts.evidence?.address) {
    console.log("EvidenceMerkle already deployed:",
      manifest.contracts.evidence.address, "— reuse (delete from latest.json to force)");
    return;
  }
  const [deployer] = await hre.ethers.getSigners();
  const bal = await hre.ethers.provider.getBalance(deployer.address);
  console.log("deployer:", deployer.address, "balance:", hre.ethers.formatEther(bal), "ETH");

  const f = await hre.ethers.getContractFactory("EvidenceMerkle");
  const ev = await f.deploy();
  await ev.waitForDeployment();
  const addr = await ev.getAddress();
  manifest.contracts.evidence = { address: addr, name: "EvidenceMerkle" };
  fs.mkdirSync("deploy", { recursive: true });
  fs.writeFileSync(MANIFEST, JSON.stringify(manifest, null, 2));
  console.log("EvidenceMerkle deployed to:", addr, "(registered in latest.json)");
}

main().catch((e) => { console.error(e); process.exit(1); });
