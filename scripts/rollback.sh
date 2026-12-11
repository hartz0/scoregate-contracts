#!/usr/bin/env bash
set -euo pipefail

# Usage: scripts/rollback.sh <network> <admin-identity> <contract-id> <previous-wasm-path>
#                            [--signer <identity>]... [--dry-run]
#
# Rolls a contract back to a previous WASM. The contract's configured admin set and threshold are read
# before anything is submitted, and the run stops when the signers given here cannot meet the threshold.
# --signer adds another admin co-signer; the admin-identity argument is the first one.

ROLLBACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$ROLLBACK_DIR/.." && pwd)"

DRY_RUN=false
POSITIONAL=()
EXTRA_SIGNERS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --signer)
      [ "$#" -ge 2 ] || { echo "ERROR: --signer needs an identity" >&2; exit 1; }
      EXTRA_SIGNERS+=("$2")
      shift
      ;;
    --signer=*) EXTRA_SIGNERS+=("${1#--signer=}") ;;
    --help)
      sed -n '3,10p' "$0"
      exit 0
      ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

NETWORK="${1:?ERROR: network argument is required (testnet|futurenet|mainnet)}"
ADMIN_IDENTITY="${2:?ERROR: admin-identity argument is required}"
TARGET_CONTRACT_ID="${3:?ERROR: target-contract-id argument is required}"
PREVIOUS_WASM_PATH="${4:?ERROR: previous-wasm-path argument is required}"
ADMIN_ADDRESS=$(soroban keys address "$ADMIN_IDENTITY" 2>/dev/null || echo "$ADMIN_IDENTITY")

# ── Admin signers ─────────────────────────────────────────────
# The contract wants the admin set's co-signers in one call, and a deployment configured for M-of-N
# needs M of them. The admin-identity stays first, so a single-admin contract submits exactly the same
# one-element array it always did.
SIGNER_ADDRESSES=("$ADMIN_ADDRESS")
for identity in "${EXTRA_SIGNERS[@]+"${EXTRA_SIGNERS[@]}"}"; do
  [ -n "$identity" ] || continue
  address=$(soroban keys address "$identity" 2>/dev/null || echo "$identity")
  duplicate=false
  for seen in "${SIGNER_ADDRESSES[@]}"; do
    [ "$seen" = "$address" ] && duplicate=true
  done
  [ "$duplicate" = true ] || SIGNER_ADDRESSES+=("$address")
done

SIGNERS_JSON=$(printf '["%s"' "${SIGNER_ADDRESSES[0]}")
for address in "${SIGNER_ADDRESSES[@]:1}"; do
  SIGNERS_JSON+=$(printf ',"%s"' "$address")
done
SIGNERS_JSON+=']'

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

log() { echo "==> $*"; }

# ── Safety check ──────────────────────────────────────────────
if [ "$NETWORK" = "mainnet" ]; then
  echo ""
  echo "  ╔══════════════════════════════════════════════════════╗"
  echo "  ║  MAINNET ROLLBACK — this action cannot be undone    ║"
  echo "  ╚══════════════════════════════════════════════════════╝"
  echo ""
  if [ "$DRY_RUN" = true ]; then
    # A dry run changes nothing, so it must not wait for input; say what a live run would ask.
    echo "[dry-run] A live mainnet run stops here until 'rollback-mainnet' is typed; no prompt in a dry run."
  else
    read -rp "  Type 'rollback-mainnet' to confirm: " CONFIRM
    [ "$CONFIRM" = "rollback-mainnet" ] || { echo "Aborted."; exit 1; }
  fi
fi

# ── Validate previous WASM ────────────────────────────────────
if [ ! -f "$PREVIOUS_WASM_PATH" ]; then
  echo "ERROR: Previous WASM not found at $PREVIOUS_WASM_PATH" >&2
  exit 1
fi

PREVIOUS_WASM_HASH=$(sha256sum "$PREVIOUS_WASM_PATH" | awk '{print $1}')
log "Previous WASM SHA-256: $PREVIOUS_WASM_HASH"

# ── Check the configured admin threshold ──────────────────────
# Nothing is submitted until the contract's own M-of-N configuration is satisfied, so a two-of-three
# deployment cannot half-authorize a rollback and find out on chain.
view() {
  local out
  out=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    "$@" 2>/dev/null) || return 1
  out="${out#\"}"
  out="${out%\"}"
  printf '%s\n' "$out"
}

check_admin_threshold() {
  local threshold configured_output="" configured=() provided=0 need
  if ! threshold=$(view get_admin_threshold) || ! [[ "$threshold" =~ ^[0-9]+$ ]]; then
    if [ "$DRY_RUN" = true ]; then
      echo "[dry-run] could not read get_admin_threshold on $NETWORK; a live run stops here, before anything is submitted."
      return 0
    fi
    echo "ERROR: could not read the contract's admin threshold (get_admin_threshold) on $NETWORK." >&2
    echo "       Nothing was submitted. Check the network and the contract id, then run again." >&2
    return 1
  fi
  configured_output=$(view get_admin_set) || configured_output=""
  while IFS= read -r address; do
    [ -n "$address" ] && configured+=("$address")
  done < <(printf '%s' "$configured_output" | grep -oE '[GC][A-Z2-7]{55}' || true)

  for address in "${SIGNER_ADDRESSES[@]}"; do
    if [ "${#configured[@]}" -gt 0 ] && ! printf '%s\n' "${configured[@]}" | grep -qx "$address"; then
      echo "ERROR: $address is not in the contract's admin set; nothing was submitted." >&2
      echo "       Configured admins: ${configured[*]}" >&2
      return 1
    fi
    provided=$((provided + 1))
  done

  if [ "$provided" -lt "$threshold" ]; then
    need=$((threshold - provided))
    echo "ERROR: this rollback is configured for $threshold of ${#configured[@]} admin signatures and $provided were given." >&2
    echo "       Add $need more with --signer <identity>; nothing was submitted." >&2
    for address in "${configured[@]+"${configured[@]}"}"; do
      printf '%s\n' "${SIGNER_ADDRESSES[@]}" | grep -qx "$address" || echo "       missing: $address" >&2
    done
    return 1
  fi
  log "Admin threshold satisfied: $provided of ${#configured[@]} configured admins (threshold $threshold)"
}

if ! check_admin_threshold; then
  exit 1
fi

# ── Step 0: Install the previous WASM ─────────────────────────
log "Step 0: Installing previous WASM binary to ledger"
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract install --wasm $PREVIOUS_WASM_PATH --source $ADMIN_IDENTITY --network $NETWORK"
else
  INSTALL_OUTPUT=$(soroban contract install \
    --wasm "$PREVIOUS_WASM_PATH" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" 2>&1)
  log "Install output: $INSTALL_OUTPUT"
fi

# ── Step 1: Propose the previous WASM ─────────────────────────
log "Step 1: Proposing rollback upgrade (previous WASM hash)"
if [ "$DRY_RUN" = true ]; then
  ROLLBACK_PROPOSAL_ID="<PROPOSAL_ID_PLACEHOLDER>"
  echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- propose_upgrade --admin-signers '$SIGNERS_JSON' --new-wasm-hash $PREVIOUS_WASM_HASH"
else
  PROPOSAL_OUTPUT=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    propose_upgrade \
    --admin-signers "$SIGNERS_JSON" \
    --new-wasm-hash "$PREVIOUS_WASM_HASH" 2>&1)
  log "Proposal output: $PROPOSAL_OUTPUT"
fi

# ── Step 2: Monitor the delay ─────────────────────────────────
log "Step 2: Waiting for upgrade delay to elapse"
log "   Check pending upgrade status with:"
log "   soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- get_pending_upgrade"
log "   Execute only after executable_after has passed."

# ── Step 3: Execute the rollback ──────────────────────────────
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] A live run asks 'Execute the rollback upgrade now? (yes/no)' here and stops unless the answer is 'yes'; no prompt in a dry run."
else
  read -rp "  Execute the rollback upgrade now? (yes/no): " EXECUTE_CONFIRM
  [ "$EXECUTE_CONFIRM" = "yes" ] || { log "Rollback aborted by operator."; exit 0; }
fi

log "Step 3: Executing rollback upgrade"
if [ "$DRY_RUN" = true ]; then
  echo "[dry-run] soroban contract invoke --id $TARGET_CONTRACT_ID --source $ADMIN_IDENTITY --network $NETWORK -- execute_upgrade --admin-signers '$SIGNERS_JSON'"
else
  EXECUTE_OUTPUT=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    execute_upgrade \
    --admin-signers "$SIGNERS_JSON" 2>&1)
  log "Execute output: $EXECUTE_OUTPUT"
fi

# ── Step 4: Verify rollback ───────────────────────────────────
log "Step 4: Verifying rollback"
if [ "$DRY_RUN" = false ]; then
  VERIFY_VERSION=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_version 2>/dev/null || echo "VERIFY_FAILED")

  if [ "$VERIFY_VERSION" = "VERIFY_FAILED" ]; then
    log "ERROR: Rollback verification failed — get_version returned an error."
    exit 1
  fi

  log "Rollback contract version: $VERIFY_VERSION"

  VERIFY_ADMIN=$(soroban contract invoke \
    --id "$TARGET_CONTRACT_ID" \
    --source "$ADMIN_IDENTITY" \
    --network "$NETWORK" \
    -- \
    get_admin 2>/dev/null || echo "VERIFY_FAILED")

  if [ "$VERIFY_ADMIN" = "VERIFY_FAILED" ]; then
    log "ERROR: Rollback verification failed — get_admin returned an error."
    exit 1
  fi

  log "Rollback admin verified: $VERIFY_ADMIN"

  # get_version and get_admin cannot tell the reviewed previous binary from another one, so
  # compare the code the contract now runs with the WASM installed in Step 0.
  ACTIVE_WASM_FILE=$(mktemp)
  trap 'rm -f "$ACTIVE_WASM_FILE"' EXIT
  if ! soroban contract fetch \
    --id "$TARGET_CONTRACT_ID" \
    --network "$NETWORK" \
    --out-file "$ACTIVE_WASM_FILE" >/dev/null 2>&1; then
    log "ERROR: Rollback verification failed — could not read the active contract code."
    log "   Expected WASM hash: $PREVIOUS_WASM_HASH"
    exit 1
  fi

  ACTIVE_WASM_HASH=$(sha256sum "$ACTIVE_WASM_FILE" | awk '{print $1}')
  if [ -z "$ACTIVE_WASM_HASH" ] || [ "$ACTIVE_WASM_HASH" != "$PREVIOUS_WASM_HASH" ]; then
    log "ERROR: Rollback verification failed — the active WASM is not the previous WASM."
    log "   Expected WASM hash: $PREVIOUS_WASM_HASH"
    log "   Observed WASM hash: ${ACTIVE_WASM_HASH:-<none>}"
    exit 1
  fi

  log "Active WASM hash matches the previous WASM: $ACTIVE_WASM_HASH"
else
  echo "[dry-run] soroban contract fetch --id $TARGET_CONTRACT_ID --network $NETWORK --out-file <tmp> && sha256sum <tmp>  # must equal $PREVIOUS_WASM_HASH"
fi

# ── Step 5: Replay verification ───────────────────────────────
log "Step 5: Replaying test data against rolled-back contract"
log "   Run: cargo test -p replay -- --nocapture"
log "   Run: cargo run -p replay --manifest-path tools/replay/Cargo.toml"

# ── Summary ────────────────────────────────────────────────────
echo ""
log "── Rollback complete ──"
log "Network:              $NETWORK"
log "Contract:             $TARGET_CONTRACT_ID"
log "Previous WASM hash:   $PREVIOUS_WASM_HASH"
log "Active WASM hash:     ${ACTIVE_WASM_HASH:-not checked (dry run)}"
log "────────────────────────────────────────"
echo ""
log "IMPORTANT: Re-run full verification suite against the rolled-back contract."
log "Notify all integrators that the contract has been rolled back."
echo ""