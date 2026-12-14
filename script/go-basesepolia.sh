#!/usr/bin/env bash
# One-shot Base Sepolia bring-up: deploy, allowlist one validator, wire the service env.
# Needs the deployer funded with Base Sepolia ETH (~0.00004) and test USDC.
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="$PATH:$HOME/.foundry/bin"
set -a; . "$HOME/.hermes/x402-deployer.env"; set +a

RPC="${BASE_SEPOLIA_RPC:?}"
export ERC8004_IDENTITY=0x8004A818BFB912233c491871b3d84c89A494BD9e   # testnet pair, not mainnet
export ERC8004_REPUTATION=0x8004B663056A597Dffe9eCcC1965A193B7388713
USDC=0x036CbD53842c5426634e7929541eC2318f3dCF7e                      # Base Sepolia USDC, 6 decimals
SERVICE_URL="${SERVICE_URL:-http://127.0.0.1:8402}"
VALIDATOR="${VALIDATOR:-$X402_DEPLOYER_ADDR}"
export REVIEWER="${REVIEWER:-$X402_DEPLOYER_ADDR}"
export REVIEW_ABOVE="${REVIEW_ABOVE:-100000000}" # 100 USDC; 0 desactiva la porta humana
export FEEDBACK_BASE_URI="${FEEDBACK_BASE_URI:-$SERVICE_URL}"

echo "deployer $X402_DEPLOYER_ADDR  balance $(cast balance "$X402_DEPLOYER_ADDR" --rpc-url "$RPC")"
echo "usdc     $(cast call "$USDC" 'balanceOf(address)(uint256)' "$X402_DEPLOYER_ADDR" --rpc-url "$RPC")"

forge script script/Deploy.s.sol --rpc-url "$RPC" --private-key "$X402_DEPLOYER_KEY" --broadcast --start-fresh >/dev/null
REGISTRY=$(python3 -c "
import json,sys
d=json.load(open('broadcast/Deploy.s.sol/84532/run-latest.json'))
print([t['contractAddress'] for t in d['transactions'] if t.get('contractName')=='ParticipationRegistry'][0])")
echo "registry $REGISTRY"

cast send "$REGISTRY" 'setValidator(address,bool)' "$VALIDATOR" true \
  --rpc-url "$RPC" --private-key "$X402_DEPLOYER_KEY" >/dev/null
echo "validator $VALIDATOR allowed"

SVC="$(dirname "$0")/../../x402-service/.env"
umask 077
cat > "$SVC" <<ENV
REGISTRY=$REGISTRY
PAY_TO=$X402_DEPLOYER_ADDR
SERVER_KEY=$X402_DEPLOYER_KEY
RPC_URL=$RPC
CHAIN_ID=84532
USDC=$USDC
FACILITATOR_URL=https://x402.org/facilitator
IDENTITY=$ERC8004_IDENTITY
TOKEN_NAME=USDC
TOKEN_VERSION=2
ENV
echo "wrote $SVC"
echo "next: cd x402-service && npm start   (needs test USDC on $X402_DEPLOYER_ADDR)"
