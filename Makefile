.PHONY: demo verify agents test evidence clean node

## One-command demo: node + deploy + simulate + agents + dashboard (Ctrl+C to stop)
demo:
	bash scripts/demo.sh --keep

## Headless end-to-end verification run (CI-friendly): exits when done
verify:
	bash scripts/demo.sh

## Agent-to-agent trade demo: fresh node + deploy + seven scripted scenarios
agents:
	bash scripts/agents.sh

## Sepolia end-to-end: deploy + Sourcify verify + agent suite on the live chain
## (needs .env: SEPOLIA_RPC_URL + a funded throwaway SEPOLIA_PRIVATE_KEY)
testnet:
	bash scripts/testnet.sh

## Foundry unit + invariant tests
test:
	forge test

## Regenerate + verify the hash-chained evidence file
evidence:
	python3 scripts/make_evidence.py && python3 scripts/verify_evidence.py

node:
	npx hardhat node

clean:
	forge clean
	rm -rf out cache artifacts deploy/latest.json
