#!/usr/bin/env bash
# Deployment wrapper. Builds from the REPOSITORY ROOT with the root foundry.toml (solc 0.8.28, cancun, optimizer 200,
# bytecode_hash = "none"), the one configuration the contracts were audited and are verified with. (Launch audit
# finding a252b8a6: this script used to build a second copy of the sources in contracts/ without bytecode_hash =
# "none", which gives different bytecode.) The IMD PICKS launch itself is deployed by IdentityMD's project factory
# (docs/LAUNCH.md); this wrapper is the rehearsal and the fallback for a separately authorized deployment.
#   ./deploy.sh dry         simulate on a fork of Mainnet: no key, no broadcast, prints addresses and gas
#   ./deploy.sh broadcast   SEPARATELY AUTHORIZED deployment only; signs with the requester's keystore account
# Both contracts are always deployed, escrow first. The verifier is the launch brief's immutable verifier, fixed in
# script/Deploy.s.sol; VERIFIER_ADDRESS, when set, must equal it.
# Environment:
#   ETH_RPC_URL            Mainnet JSON-RPC (default https://ethereum-rpc.publicnode.com)
#   DEPLOYER_ACCOUNT       name of a `cast wallet import` keystore (broadcast only; never a raw key in env)
#   ETHERSCAN_API_KEY      optional; with it, broadcast also verifies on Etherscan (Sourcify is used otherwise)
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-dry}"
RPC="${ETH_RPC_URL:-https://ethereum-rpc.publicnode.com}"
export FOUNDRY_OUT="${FOUNDRY_OUT:-${TMPDIR:-/tmp}/imd-picks-forge/out}"
export FOUNDRY_CACHE_PATH="${FOUNDRY_CACHE_PATH:-${TMPDIR:-/tmp}/imd-picks-forge/cache}"
export FOUNDRY_BROADCAST="${FOUNDRY_BROADCAST:-${TMPDIR:-/tmp}/imd-picks-forge/broadcast}"
case "$MODE" in
  dry)
    forge script script/Deploy.s.sol --root "$PWD" --fork-url "$RPC" -vv ;;
  broadcast)
    : "${DEPLOYER_ACCOUNT:?set DEPLOYER_ACCOUNT to the authorized keystore account}"
    VERIFY=(--verify --verifier sourcify)
    if [ -n "${ETHERSCAN_API_KEY:-}" ]; then VERIFY=(--verify --etherscan-api-key "$ETHERSCAN_API_KEY"); fi
    forge script script/Deploy.s.sol --root "$PWD" --rpc-url "$RPC" --account "$DEPLOYER_ACCOUNT" --broadcast "${VERIFY[@]}" -vv ;;
  *) echo "usage: $0 dry|broadcast" >&2; exit 2 ;;
esac
