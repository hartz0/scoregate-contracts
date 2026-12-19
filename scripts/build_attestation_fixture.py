#!/usr/bin/env python3
"""Build a signed `ScoreAttestationInput` for `submit_score`, for isolated-deployment drills.

The attestation layout is specified in docs/attestation-spec.md (section 3): a SHA-256 commitment
over a 211-byte preimage, signed with secp256k1 over that digest (no further hashing), with the
recovery id in byte 64 of the signature. This script uses only the Python standard library.

    ATTESTATION_SIGNING_KEY_FILE=/path/to/key.hex \\
      scripts/build_attestation_fixture.py --contract C... --wallet G... --pair INJ_TEST \\
        --score 50 --timestamp 1700000000 --confidence 80 --model-version 1 \\
        --contract-version 4 --nonce 0 --network testnet

The signing key is read from the file named by ATTESTATION_SIGNING_KEY_FILE (64 hex characters),
never from the command line, and is never printed. The JSON on stdout is the value for
`--attestation-input`.

    --print-pubkey   print the signing key's public key as hex, compressed on the first line and
                     uncompressed on the second, to compare with `get_service_pubkey`
    --self-test      check the preimage against the golden digest pinned in
                     contracts/scoregate-score/src/test_attestation_domain_compat.rs, and the
                     signer against a published RFC 6979 vector

Address kinds: `--contract` must be a contract StrKey (version byte 2, `C...`). `--wallet` must be
an address StrKey: an account StrKey (version byte 6, `G...`) or a muxed account StrKey (version
byte 12, `M...`). Other StrKey kinds (seeds, pre-auth transactions, signed payloads, claimable
balances, liquidity pools, contract data) are rejected.
"""
import argparse
import base64
import hashlib
import hmac
import json
import os
import sys

# secp256k1 domain parameters.
P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (
    0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
    0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8,
)

NETWORK_PASSPHRASES = {
    "testnet": "Test SDF Network ; September 2015",
    "futurenet": "Test SDF Future Network ; October 2022",
    "mainnet": "Public Global Stellar Network ; September 2015",
}

PREIMAGE_LEN = 211

# Numeric input domains enforced before encoding the signed message.
MAX_SCORE = 100
MAX_U32 = 0xFFFFFFFF
MAX_U64 = 0xFFFFFFFFFFFFFFFF

# StrKey version bytes (see SEP-23).
STRKEY_ACCOUNT = 6
STRKEY_CONTRACT = 2
STRKEY_MUXED_ACCOUNT = 12

# Supported address kinds for each CLI argument.
CONTRACT_ADDRESS_KINDS = (STRKEY_CONTRACT,)
WALLET_ADDRESS_KINDS = (STRKEY_ACCOUNT, STRKEY_MUXED_ACCOUNT)


def point_add(a, b):
    if a is None:
        return b
    if b is None:
        return a
    if a[0] == b[0] and (a[1] + b[1]) % P == 0:
        return None
    if a == b:
        lam = 3 * a[0] * a[0] * pow(2 * a[1], -1, P) % P
    else:
        lam = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (lam * lam - a[0] - b[0]) % P
    return (x, (lam * (a[0] - x) - a[1]) % P)


def point_mul(k, point):
    result = None
    while k:
        if k & 1:
            result = point_add(result, point)
        point = point_add(point, point)
        k >>= 1
    return result


def point_from_x(x, odd):
    y2 = (pow(x, 3, P) + 7) % P
    y = pow(y2, (P + 1) // 4, P)
    if y * y % P != y2:
        raise ValueError("x is not on the curve")
    return (x, y if (y & 1) == odd else P - y)


def compress(point):
    return bytes([2 + (point[1] & 1)]) + point[0].to_bytes(32, "big")


def rfc6979_k(secret, digest):
    """Deterministic nonce (RFC 6979, HMAC-SHA256, 256-bit curve order)."""
    x = secret.to_bytes(32, "big")
    h1 = (int.from_bytes(digest, "big") % N).to_bytes(32, "big")
    v = b"\x01" * 32
    k = b"\x00" * 32
    k = hmac.new(k, v + b"\x00" + x + h1, hashlib.sha256).digest()
    v = hmac.new(k, v, hashlib.sha256).digest()
    k = hmac.new(k, v + b"\x01" + x + h1, hashlib.sha256).digest()
    v = hmac.new(k, v, hashlib.sha256).digest()
    while True:
        v = hmac.new(k, v, hashlib.sha256).digest()
        candidate = int.from_bytes(v, "big")
        if 1 <= candidate < N:
            return candidate
        k = hmac.new(k, v + b"\x00", hashlib.sha256).digest()
        v = hmac.new(k, v, hashlib.sha256).digest()


def sign_prehash(secret, digest):
    """Returns (r, s, recovery_id) over a 32-byte digest, with s in the lower half of the order
    (the host rejects high-s signatures)."""
    z = int.from_bytes(digest, "big")
    k = rfc6979_k(secret, digest)
    rx, ry = point_mul(k, G)
    r = rx % N
    s = pow(k, -1, N) * (z + r * secret) % N
    recovery_id = (ry & 1) | (2 if rx >= N else 0)
    if s > N // 2:
        s = N - s
        recovery_id ^= 1
    if r == 0 or s == 0 or recovery_id > 1:
        raise ValueError("unusable signature (recovery id above 1); use a different payload")
    return r, s, recovery_id


def recover(digest, r, s, recovery_id):
    z = int.from_bytes(digest, "big")
    big_r = point_from_x(r + (N if recovery_id & 2 else 0), recovery_id & 1)
    r_inv = pow(r, -1, N)
    q = point_add(point_mul(s * r_inv % N, big_r), point_mul((-z * r_inv) % N, G))
    return q


def strkey_payload(strkey, expected_kinds=None):
    """The 32-byte payload of a StrKey (checksum and version byte verified).

    When `expected_kinds` is given, the StrKey's version byte must be one of those kinds.
    """
    raw = base64.b32decode(strkey + "=" * (-len(strkey) % 8))
    if len(strkey) != 56 or len(raw) != 35:
        raise ValueError("%r is not a 56-character StrKey address" % strkey)
    crc = 0
    for byte in raw[:-2]:
        crc ^= byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    if raw[-2:] != crc.to_bytes(2, "little"):
        raise ValueError("%r has a bad StrKey checksum" % strkey)
    version = raw[0]
    if expected_kinds is not None and version not in expected_kinds:
        raise ValueError(
            "%r has StrKey version byte %d, expected one of %s"
            % (strkey, version, ", ".join(str(k) for k in expected_kinds))
        )
    return raw[1:33]


def preimage(wallet, pair, score, benford, ml, timestamp, confidence, model_version,
             contract, network_id, contract_id, contract_version):
    pair_bytes = pair.encode("ascii")
    if len(pair_bytes) > 9:
        raise ValueError("asset pair longer than 9 characters")
    buf = b"".join([
        wallet.encode("ascii"),
        pair_bytes.ljust(9, b"\x00"),
        score.to_bytes(4, "little"),
        bytes([1 if benford else 0, 1 if ml else 0]),
        timestamp.to_bytes(8, "little"),
        confidence.to_bytes(4, "little"),
        model_version.to_bytes(4, "little"),
        contract.encode("ascii"),
        network_id,
        contract_id,
        contract_version.to_bytes(4, "little"),
    ])
    if len(buf) != PREIMAGE_LEN:
        raise ValueError("preimage is %d bytes, expected %d" % (len(buf), PREIMAGE_LEN))
    return buf


def load_secret():
    path = os.environ.get("ATTESTATION_SIGNING_KEY_FILE")
    if not path:
        sys.exit("ATTESTATION_SIGNING_KEY_FILE must name a file holding the 64-hex-character signing key")
    with open(path, encoding="ascii") as handle:
        text = handle.read().strip()
    try:
        secret = int(text, 16)
    except ValueError:
        sys.exit("the signing key file must contain hexadecimal text")
    if len(text) != 64 or not 1 <= secret < N:
        sys.exit("the signing key must be 64 hex characters and a valid secp256k1 scalar")
    return secret


def self_test():
    golden = bytes([
        180, 179, 218, 207, 114, 222, 86, 231, 61, 229, 78, 206, 250, 240, 158, 39,
        21, 171, 10, 241, 232, 21, 243, 224, 225, 146, 248, 128, 119, 254, 100, 39,
    ])
    wallet = "G" + "A" * 55
    contract = "C" + "B" * 55
    digest = hashlib.sha256(preimage(
        wallet, "XLM_USDC", 42, True, False, 1_700_000_000, 90, 1,
        contract, bytes([9] * 32), bytes([7] * 32), 4)).digest()
    assert digest == golden, "preimage digest does not match the golden vector"
    secret = 0x1
    r, s, recovery_id = sign_prehash(secret, digest)
    assert recover(digest, r, s, recovery_id) == point_mul(secret, G)
    print("self-test passed")


def _bounded_int(option, value, low, high):
    if value < low or value > high:
        raise argparse.ArgumentTypeError(
            "%s must be between %d and %d (got %d)" % (option, low, high, value)
        )
    return value


def _score(value):
    return _bounded_int("--score", value, 0, MAX_SCORE)


def _nonce(value):
    return _bounded_int("--nonce", value, 0, MAX_U64)


def _timestamp(value):
    return _bounded_int("--timestamp", value, 0, MAX_U64)


def _confidence(value):
    return _bounded_int("--confidence", value, 0, MAX_U32)


def _model_version(value):
    return _bounded_int("--model-version", value, 0, MAX_U32)


def _contract_version(value):
    return _bounded_int("--contract-version", value, 0, MAX_U32)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--contract", required=True)
    parser.add_argument("--wallet", required=True)
    parser.add_argument("--pair", required=True)
    parser.add_argument("--score", required=True, type=_score)
    parser.add_argument("--timestamp", required=True, type=_timestamp)
    parser.add_argument("--confidence", required=True, type=_confidence)
    parser.add_argument("--model-version", required=True, type=_model_version)
    parser.add_argument("--contract-version", required=True, type=_contract_version)
    parser.add_argument("--nonce", required=True, type=_nonce)
    parser.add_argument("--network", required=True, choices=sorted(NETWORK_PASSPHRASES))
    parser.add_argument("--benford", action="store_true")
    parser.add_argument("--ml", action="store_true")
    parser.add_argument("--print-pubkey", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if args.self_test:
        self_test()
        return
    secret = load_secret()
    if args.print_pubkey:
        point = point_mul(secret, G)
        print(compress(point).hex())
        print((b"\x04" + point[0].to_bytes(32, "big") + point[1].to_bytes(32, "big")).hex())
        return
    try:
        contract_id = strkey_payload(args.contract, CONTRACT_ADDRESS_KINDS)
        wallet_id = strkey_payload(args.wallet, WALLET_ADDRESS_KINDS)
    except ValueError as exc:
        sys.exit(str(exc))
    network_id = hashlib.sha256(NETWORK_PASSPHRASES[args.network].encode("ascii")).digest()
    digest = hashlib.sha256(preimage(
        args.wallet, args.pair, args.score, args.benford, args.ml, args.timestamp,
        args.confidence, args.model_version, args.contract, network_id, contract_id,
        args.contract_version)).digest()
    r, s, recovery_id = sign_prehash(secret, digest)
    signature = r.to_bytes(32, "big") + s.to_bytes(32, "big") + bytes([recovery_id])
    fixture = {
        "wallet": args.wallet,
        "pair": args.pair,
        "score": args.score,
        "benford": args.benford,
        "ml": args.ml,
        "timestamp": args.timestamp,
        "confidence": args.confidence,
        "model_version": args.model_version,
        "contract": args.contract,
        "network": args.network,
        "contract_version": args.contract_version,
        "nonce": args.nonce,
        "signature": base64.b64encode(signature).decode("ascii"),
    }
    print(json.dumps(fixture))


if __name__ == "__main__":
    main()
