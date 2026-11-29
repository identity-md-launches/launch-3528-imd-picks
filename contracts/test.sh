#!/usr/bin/env bash
# Reproducible contract checks, run from the REPOSITORY ROOT with the root foundry.toml (solc 0.8.28, cancun,
# optimizer 200, bytecode_hash = "none", fuzz 1000 runs, invariant 128 x 60, fail_on_revert). The sources live in
# src/, test/ and script/ at the root only (launch audit finding a252b8a6: the copy that used to live in contracts/
# was built without bytecode_hash = "none"). Build output goes outside the repository's tracked paths.
# The Mainnet fork suite is reported as SKIPPED unless FORK_URL is set.
set -euo pipefail
cd "$(dirname "$0")/.."
export FOUNDRY_OUT="${FOUNDRY_OUT:-${TMPDIR:-/tmp}/imd-picks-forge/out}"
export FOUNDRY_CACHE_PATH="${FOUNDRY_CACHE_PATH:-${TMPDIR:-/tmp}/imd-picks-forge/cache}"
forge build --root "$PWD" --sizes
forge test --root "$PWD" -vv "$@"
# Refresh the committed ABIs from the compiled artifacts.
for c in ImdPicksEscrow ImdPicksRefundReserve; do
  node -e 'const a=require(process.argv[1]);require("fs").writeFileSync(process.argv[2],JSON.stringify(a.abi,null,2)+"\n")' "$FOUNDRY_OUT/$c.sol/$c.json" "contracts/abi/$c.json"
done
