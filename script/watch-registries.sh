#!/usr/bin/env bash
# Fixa la implementació ERC-1967 de cada registre 8004 i alerta si canvia.
#
#   script/watch-registries.sh pin     → desa l'estat actual com a referència
#   script/watch-registries.sh check   → compara i surt amb codi 1 si alguna cosa s'ha mogut
#
# Un `Upgraded` en un registre del qual depèn l'escrow és un incident operatiu: els proxies
# tenen un owner EOA únic i no hi ha timelock.
set -euo pipefail
MODE="${1:-check}"
CHAIN="${CHAIN:-84532}"

case "$CHAIN" in
  84532) RPC="${RPC:-https://sepolia.base.org}"; ID=0x8004A818BFB912233c491871b3d84c89A494BD9e; REP=0x8004B663056A597Dffe9eCcC1965A193B7388713 ;;
  8453)  RPC="${RPC:-https://mainnet.base.org}"; ID=0x8004A169FB4a3325136EB29fA0ceB6D2e539a432; REP=0x8004BAa17C55a88189AE136b182e5fdA19dE9b63 ;;
  1)     RPC="${RPC:-https://eth.publicnode.com}"; ID=0x8004A169FB4a3325136EB29fA0ceB6D2e539a432; REP=0x8004BAa17C55a88189AE136b182e5fdA19dE9b63 ;;
  *) echo "chain no suportada: $CHAIN" >&2; exit 2 ;;
esac

export PATH="$PATH:$HOME/.foundry/bin"
OUT="$HOME/.hermes/registry-pins-$CHAIN.json"
# ranura ERC-1967: keccak256("eip1967.proxy.implementation") - 1
SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc

snap() {
  python3 - "$1" "$2" "$SLOT" "$RPC" <<'PY'
import json, subprocess, sys
name, addr, slot, rpc = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
slot = subprocess.run(["cast", "storage", addr, slot, "--rpc-url", rpc], capture_output=True, text=True).stdout.strip()
impl = "0x" + slot[-40:] if slot else "?"
code = subprocess.run(["cast", "codehash", addr, "--rpc-url", rpc], capture_output=True, text=True).stdout.strip()
print(json.dumps({"name": name, "proxy": addr, "implementation": impl, "codehash": code}))
PY
}

if [ "$MODE" = "pin" ]; then
  { snap identity "$ID"; snap reputation "$REP"; } | python3 -c 'import json,sys; print(json.dumps([json.loads(l) for l in sys.stdin], indent=1))' > "$OUT"
  echo "pinned → $OUT"; cat "$OUT"; exit 0
fi

[ -f "$OUT" ] || { echo "no hi ha cap pin; corre primer: $0 pin" >&2; exit 2; }
NOW="$(snap identity "$ID"; snap reputation "$REP")"
if diff <(echo "$NOW") <(python3 -c 'import json,sys; [print(json.dumps(x)) for x in json.load(open(sys.argv[1]))]' "$OUT") > /tmp/pin.diff; then
  echo "sense canvis a la cadena $CHAIN"
else
  echo "CANVI DE IMPLEMENTACIÓ a la cadena $CHAIN:"; cat /tmp/pin.diff; exit 1
fi
