#!/usr/bin/env bash
# Reescriu només les claus que el servei necessita, sense desplegar res.
# Útil després de canviar de registre o d'adreça.
set -euo pipefail
set -a; . "$HOME/.hermes/x402-deployer.env"; set +a
REGISTRY="${1:?cal la adreca del registre}"
SVC="$(dirname "$0")/../../x402-service/.env"
umask 077
cat > "$SVC" <<ENV
REGISTRY=$REGISTRY
PAY_TO=$X402_DEPLOYER_ADDR
SERVER_KEY=$X402_DEPLOYER_KEY
RPC_URL=$BASE_SEPOLIA_RPC
CHAIN_ID=84532
USDC=0x036CbD53842c5426634e7929541eC2318f3dCF7e
FACILITATOR_URL=https://x402.org/facilitator
IDENTITY=0x8004A818BFB912233c491871b3d84c89A494BD9e
TOKEN_NAME=USDC
TOKEN_VERSION=2
ENV
echo "env reescrit per al registre $REGISTRY"
