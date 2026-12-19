#!/usr/bin/env bash
# --- usage ---
# Build, optimize, deploy and initialize the ScoreGate score contract.
#
# Usage:
#   ./deploy.sh [options] <network> <admin-identity> <service-address>
#
# Options:
#   --dry-run          Print the commands that would be executed without running them.
#   --check-toolchain  Validate the reviewed manifest and local tool versions, then exit.
#   --manifest <path>  Override the default reviewed manifest path for <network>.
#   --help             Show this help message.
#
# Arguments:
#   network           reviewed deployment manifest selector (e.g. testnet, futurenet, mainnet)
#   admin-identity    stellar/soroban CLI identity used to deploy and initialize
#   service-address   Stellar public key authorised to call submit_score
#
# See docs/network-matrix.md for the supported deployment profiles and
# failure modes.
# --- end usage ---

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/validate_manifest.sh
source "$SCRIPT_DIR/deploy/validate_manifest.sh"

print_usage() {
  # Extract the usage block delimited by the marker comments in the header.
  # The markers are validated first so a broken header fails loudly (non-zero
  # exit, clear error) instead of leaking shell source into --help output or
  # silently truncating the usage text.
  grep -q '^# --- usage ---$' "$0" || {
    echo "ERROR: $0 is missing the '# --- usage ---' marker." >&2
    return 1
  }
  grep -q '^# --- end usage ---$' "$0" || {
    echo "ERROR: $0 is missing the '# --- end usage ---' marker." >&2
    return 1
  }
  awk '
    /^# --- usage ---$/     { in_usage = 1; next }
    /^# --- end usage ---$/ { in_usage = 0; next }
    in_usage                { sub(/^# ?/, ""); print }
  ' "$0"
}

DRY_RUN=false
CHECK_TOOLCHAIN_ONLY=false
MANIFEST_OVERRIDE=""
CANARY=false
CANARY_KEYS=false
POSITIONAL=()
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --check-toolchain)
      CHECK_TOOLCHAIN_ONLY=true
      shift
      ;;
    --manifest)
      [ "$#" -ge 2 ] || { echo "ERROR: --manifest requires a path." >&2; exit 1; }
      MANIFEST_OVERRIDE="$2"
      shift 2
      ;;
    --canary-keys)
      CANARY_KEYS=true
      shift
      ;;
    --help)
      print_usage
      exit 0
      ;;
    --canary)
      CANARY=true
      shift
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

NETWORK_SELECTOR="${1:-testnet}"
ADMIN_IDENTITY="${2:-deployer}"
SERVICE_ADDRESS="${3:-}"
if [ "$CHECK_TOOLCHAIN_ONLY" = false ] && [ -z "$SERVICE_ADDRESS" ]; then
  echo "ERROR: service-address argument is required." >&2
  exit 1
fi

MANIFEST_PATH="${MANIFEST_OVERRIDE:-"$SCRIPT_DIR/deploy/manifests/$NETWORK_SELECTOR.env"}"
EXPECTED_RUST_VERSION=""
EXPECTED_STELLAR_CLI_VERSION=""
NETWORK_ALIAS=""
NETWORK_PASSPHRASE=""
RPC_URL=""
REQUIRE_MAINNET_CONFIRMATION=""
CLI_BIN=""
CLI_LABEL=""
CARGO_BIN="cargo"
WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.wasm"
OPTIMIZED_WASM_PATH="target/wasm32-unknown-unknown/release/scoregate_score.optimized.wasm"

# ── Helpers ───────────────────────────────────────────────────────────────────

run() {
  if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

log() { echo "==> $*"; }

die() {
  echo "ERROR: $*" >&2
  exit 1
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

strip_quotes() {
  local value="$1"
  if [ "${value#\"}" != "$value" ] && [ "${value%\"}" != "$value" ]; then
    value="${value#\"}"
    value="${value%\"}"
  fi
  printf '%s' "$value"
}

# Validate a deployed contract identifier. The CLI may emit status diagnostics
# on stderr; only a single, well-formed contract ID on stdout is accepted.
validate_contract_id() {
  local raw="$1"
  local trimmed line count=0 candidate=""
  trimmed="$(trim "$raw")"
  if [ -z "$trimmed" ]; then
    echo "ERROR: deployment did not return a contract identifier." >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="$(trim "$line")"
    [ -z "$line" ] && continue
    count=$((count + 1))
    candidate="$line"
  done <<< "$trimmed"
  if [ "$count" -ne 1 ]; then
    echo "ERROR: deployment returned multiple contract identifiers; refusing to continue." >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  if ! printf '%s' "$candidate" | grep -Eq '^C[A-Z2-7]{55}$'; then
    echo "ERROR: deployment returned a malformed contract identifier: $candidate" >&2
    echo "Raw deployment output:" >&2
    printf '%s\n' "$raw" >&2
    return 1
  fi
  printf '%s' "$candidate"
}

load_manifest() {
  [ -f "$MANIFEST_PATH" ] || die "deployment manifest not found: $MANIFEST_PATH"

  local line key value line_no=0
  while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    line="$(trim "$line")"
    [ -z "$line" ] && continue
    case "$line" in
      \#*) continue ;;
    esac

    case "$line" in
      *=*) ;;
      *) die "invalid manifest entry at $MANIFEST_PATH:$line_no: expected KEY=VALUE" ;;
    esac

    key="$(trim "${line%%=*}")"
    value="$(trim "${line#*=}")"
    value="$(strip_quotes "$value")"

    case "$key" in
      SCHEMA_VERSION) SCHEMA_VERSION="$value" ;;
      NETWORK_ALIAS) NETWORK_ALIAS="$value" ;;
      NETWORK_PASSPHRASE) NETWORK_PASSPHRASE="$value" ;;
      RPC_URL) RPC_URL="$value" ;;
      REQUIRE_MAINNET_CONFIRMATION) REQUIRE_MAINNET_CONFIRMATION="$value" ;;
      EXPECTED_STELLAR_CLI_VERSION) EXPECTED_STELLAR_CLI_VERSION="$value" ;;
      *)
        die "unexpected manifest key '$key' in $MANIFEST_PATH; reviewed manifests must not carry secrets or undeclared fields"
        ;;
    esac
  done < "$MANIFEST_PATH"

  [ "${SCHEMA_VERSION:-}" = "1" ] || die "manifest schema_version must be 1 in $MANIFEST_PATH"
  [ -n "$NETWORK_ALIAS" ] || die "manifest missing NETWORK_ALIAS: $MANIFEST_PATH"
  [ -n "$NETWORK_PASSPHRASE" ] || die "manifest missing NETWORK_PASSPHRASE: $MANIFEST_PATH"
  [ -n "$RPC_URL" ] || die "manifest missing RPC_URL: $MANIFEST_PATH"
  manifest_is_valid_network_passphrase "$NETWORK_PASSPHRASE" || die "manifest NETWORK_PASSPHRASE must be a non-empty single-line value: $MANIFEST_PATH"
  manifest_is_valid_rpc_url "$RPC_URL" || die "manifest RPC_URL must be an HTTPS URL: $MANIFEST_PATH"
  [ -n "$REQUIRE_MAINNET_CONFIRMATION" ] || die "manifest missing REQUIRE_MAINNET_CONFIRMATION: $MANIFEST_PATH"
  [ -n "$EXPECTED_STELLAR_CLI_VERSION" ] || die "manifest missing EXPECTED_STELLAR_CLI_VERSION: $MANIFEST_PATH"

  case "$REQUIRE_MAINNET_CONFIRMATION" in
    true|false) ;;
    *) die "REQUIRE_MAINNET_CONFIRMATION must be true or false in $MANIFEST_PATH" ;;
  esac
}

load_expected_rust_version() {
  EXPECTED_RUST_VERSION="$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p' "$SCRIPT_DIR/rust-toolchain.toml" | head -n 1)"
  [ -n "$EXPECTED_RUST_VERSION" ] || die "failed to read pinned Rust toolchain from rust-toolchain.toml"
}

detect_cli() {
  if command -v stellar >/dev/null 2>&1; then
    CLI_BIN="stellar"
    CLI_LABEL="Stellar CLI"
    return
  fi
  if command -v soroban >/dev/null 2>&1; then
    CLI_BIN="soroban"
    CLI_LABEL="Soroban CLI"
    return
  fi
  if [ "$DRY_RUN" = true ]; then
    # Dry runs only print reviewed commands; use the current CLI name without
    # requiring the binary to be installed on the CI runner.
    CLI_BIN="stellar"
    CLI_LABEL="Stellar CLI"
    return
  fi
  die "neither 'stellar' nor 'soroban' was found in PATH"
}

extract_semver() {
  local raw="$1"
  local version
  version="$(printf '%s\n' "$raw" | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  [ -n "$version" ] || die "could not parse a semantic version from: $raw"
  printf '%s' "$version"
}

check_toolchain_versions() {
  load_expected_rust_version
  detect_cli

  local rust_raw rust_actual cli_raw cli_actual cargo_raw
  rust_raw="$(rustc --version 2>/dev/null || true)"
  cargo_raw="$(cargo --version 2>/dev/null || true)"
  [ -n "$rust_raw" ] || die "rustc is not installed. Install Rust $EXPECTED_RUST_VERSION with: rustup toolchain install $EXPECTED_RUST_VERSION"
  [ -n "$cargo_raw" ] || die "cargo is not installed. Install Rust $EXPECTED_RUST_VERSION with: rustup toolchain install $EXPECTED_RUST_VERSION"
  rust_actual="$(extract_semver "$rust_raw")"
  if [ "$rust_actual" != "$EXPECTED_RUST_VERSION" ]; then
    echo "Toolchain drift detected for Rust." >&2
    echo "  Expected: $EXPECTED_RUST_VERSION" >&2
    echo "  Actual:   $rust_actual" >&2
    echo "  Upgrade:  rustup toolchain install $EXPECTED_RUST_VERSION && rustup override set $EXPECTED_RUST_VERSION" >&2
    exit 1
  fi

  if [ "$DRY_RUN" = true ]; then
    log "Dry run: reviewed CLI target is $CLI_BIN $EXPECTED_STELLAR_CLI_VERSION"
    return
  fi

  cli_raw="$("$CLI_BIN" --version 2>/dev/null || true)"
  [ -n "$cli_raw" ] || die "$CLI_LABEL is not installed. Install version $EXPECTED_STELLAR_CLI_VERSION"
  cli_actual="$(extract_semver "$cli_raw")"
  if [ "$cli_actual" != "$EXPECTED_STELLAR_CLI_VERSION" ]; then
    echo "Toolchain drift detected for $CLI_LABEL." >&2
    echo "  Expected: $EXPECTED_STELLAR_CLI_VERSION" >&2
    echo "  Actual:   $cli_actual" >&2
    exit 1
  fi
}

# ── Main ──────────────────────────────────────────────────────────────────────

load_manifest

if [ "$CHECK_TOOLCHAIN_ONLY" = true ]; then
  check_toolchain_versions
  log "Toolchain and manifest checks passed for $NETWORK_SELECTOR."
  exit 0
fi

check_toolchain_versions

log "Building ScoreGate score contract..."
run "$CARGO_BIN" build --target wasm32-unknown-unknown --release

log "Optimizing WASM artifact..."
run "$CLI_BIN" contract optimize --wasm "$WASM_PATH" --wasm-out "$OPTIMIZED_WASM_PATH"

log "Deploying contract to $NETWORK_ALIAS..."
if [ "$DRY_RUN" = true ]; then
  run "$CLI_BIN" contract deploy --wasm "$OPTIMIZED_WASM_PATH" --network "$NETWORK_ALIAS" --source "$ADMIN_IDENTITY"
  CONTRACT_ID="<dry-run-contract-id>"
else
  DEPLOY_STDERR_FILE="$(mktemp)"
  trap 'rm -f "$DEPLOY_STDERR_FILE"' EXIT
  if ! DEPLOY_STDOUT="$("$CLI_BIN" contract deploy --wasm "$OPTIMIZED_WASM_PATH" --network "$NETWORK_ALIAS" --source "$ADMIN_IDENTITY" 2>"$DEPLOY_STDERR_FILE")"; then
    echo "ERROR: contract deployment failed." >&2
    if [ -s "$DEPLOY_STDERR_FILE" ]; then
      echo "Deployment diagnostics:" >&2
      cat "$DEPLOY_STDERR_FILE" >&2
    fi
    exit 1
  fi
  if [ -s "$DEPLOY_STDERR_FILE" ]; then
    log "Deployment diagnostics:"
    cat "$DEPLOY_STDERR_FILE" >&2
  fi
  CONTRACT_ID="$(validate_contract_id "$DEPLOY_STDOUT")" || exit 1
fi

log "Initializing contract $CONTRACT_ID..."
run "$CLI_BIN" contract invoke --id "$CONTRACT_ID" --network "$NETWORK_ALIAS" --source "$ADMIN_IDENTITY" -- initialize --admin "$ADMIN_IDENTITY" --service "$SERVICE_ADDRESS"

log "Deployment complete: $CONTRACT_ID"
