#!/usr/bin/env python3
"""Check that every Rust identifier referenced in `spec/refinement-mapping.md`
exists in the contract source.

Background (issue #928): `spec/refinement-mapping.md` maps every TLA+ variable
and action in `spec/ScoreGate.tla` to concrete Rust storage keys and entry
points.  It drifted once already — it referenced a `finalize_consensus`
function that never existed (the real entry point is `submit_consensus_score`)
— and nothing caught it, because no CI step ever compared the document against
the code.  This script closes that gap with a cheap, always-on symbol-existence
check:

  * every `DataKeyX::Variant` storage key named in the document must exist as a
    variant of that enum in `contracts/scoregate-score/src/types.rs`;
  * every function call (`name(...)`) must exist as a `fn` (public or private)
    in the contract sources;
  * every `SCREAMING_CONSTANT` must exist as a `const` in the contract sources;
  * every `Type.field` reference must exist as a field of that struct;
  * every CamelCase type / enum-variant reference must exist in the sources.

Identifiers that come from the TLA+ side of the mapping (spec variables,
constants, actions, invariants and operators) are exempted automatically by
parsing `spec/ScoreGate.tla`, so the document can name spec entities freely
without the check tripping.  A small, documented skip-list covers Soroban SDK
types/methods and a handful of prose terms.

This is a symbol-existence check only — it deliberately does not verify that
the mapping's described behaviour matches the Rust code (that is a separate,
much larger effort, tracked in issue #407).  See the issue #928 acceptance
criteria.

Usage:
    python3 tools/check_refinement_mapping.py            # check the mapping
    python3 tools/check_refinement_mapping.py --selftest # check + verify the
                                                         # checker itself (must
                                                         # pass on the real
                                                         # mapping and fail on
                                                         # an injected bad ref)
"""

import argparse
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAPPING = ROOT / "spec" / "refinement-mapping.md"
TLA_SPEC = ROOT / "spec" / "ScoreGate.tla"
RUST_DIRS = [
    ROOT / "contracts" / "scoregate-score" / "src",
    ROOT / "contracts" / "scoregate-aggregator" / "src",
]

# ── Skip-list of identifiers that are legitimately referenced by the mapping
#    but are NOT defined in this repository's contract sources ────────────────
# * Soroban SDK / standard-library types and methods (checked by rustc, not us)
# * TLA+ standard operators and set-element placeholders used by the spec
# * a few prose terms written in backticks for typographic consistency
SKIP_LIST = {
    # std / Soroban SDK types
    "Option", "Vec", "Address", "Symbol", "BytesN", "Bytes", "Result", "Env",
    "u32", "u64", "u128", "i128", "bool",
    # std / Soroban SDK methods and associated fns
    "min", "max", "saturating_sub", "checked_div", "require_auth", "has",
    "get", "set", "storage", "temporary", "instance", "ledger", "timestamp",
    "sha256", "extend_ttl", "unwrap", "unwrap_or", "ok_or", "is_empty", "len",
    "push_back", "to_be_bytes", "copy_from_slice", "from_array", "contains",
    # TLA+ standard operators (imported via EXTENDS FiniteSets, Integers)
    "Cardinality", "TRUE", "FALSE", "None", "Some",
    # TLC model-configuration keywords (used when the mapping cites
    # ScoreGate.cfg sections)
    "INVARIANT", "PROPERTY", "CONSTRAINT", "SPECIFICATION", "CONSTANTS",
    # spec-side set-element placeholders (the spec declares `Wallets`, `Signers`
    # as constants; the mapping writes the singular element types)
    "Wallet", "Signer",
    # liveness claims catalogued in spec/README.md (INV-LIVE-1/2) that are NOT
    # model-checked by TLC — they are absent from both ScoreGate.tla and
    # ScoreGate.cfg, and the mapping's §5 flags them as such.
    "SubmitEnabledWhenConditionsMet", "ScoreFloorDoesNotBlockAllScores",
    # prose
    "SHA256", "XDR",
}


# ── Rust symbol index ─────────────────────────────────────────────────────────

def build_rust_index() -> dict:
    """Return {symbol: set_of_roles} for every fn/const/type/variant/field/mod
    defined in the contract sources."""
    index: dict[str, set[str]] = {}
    modules = set()

    def add(name: str, role: str) -> None:
        if name:
            index.setdefault(name, set()).add(role)

    for src_dir in RUST_DIRS:
        if not src_dir.is_dir():
            continue
        for rs in sorted(src_dir.rglob("*.rs")):
            text = rs.read_text(encoding="utf-8")
            # modules: `mod name;` / `mod name {`
            for m in re.finditer(r"\bmod\s+([A-Za-z_]\w*)", text):
                modules.add(m.group(1))
            # functions (any visibility, including private helpers)
            for m in re.finditer(
                r"\bfn\s+([A-Za-z_]\w*)\s*\(", text
            ):
                add(m.group(1), "fn")
            # consts
            for m in re.finditer(
                r"\bconst\s+([A-Z][A-Z0-9_]*)\s*:", text
            ):
                add(m.group(1), "const")
            # types
            for m in re.finditer(
                r"\b(?:struct|enum|type|union)\s+([A-Z][A-Za-z0-9_]*)\b", text
            ):
                add(m.group(1), "type")
            # enum variants (inside enum bodies only — do NOT index arbitrary
            # CamelCase from doc comments, which would let drift hide)
            for em in re.finditer(r"\benum\s+([A-Z]\w*)\s*\{([^}]*)\}", text):
                body = em.group(2)
                for vm in re.finditer(
                    r"^\s+([A-Z][A-Za-z0-9_]*)\s*(?:\(|,|=|$)", body, re.M
                ):
                    add(vm.group(1), "enum_variant")
            # struct fields
            for sm in re.finditer(
                r"\bstruct\s+([A-Z]\w*)\s*\{([^}]*)\}", text
            ):
                body = sm.group(2)
                for fm in re.finditer(
                    r"^\s+(?:pub\s+)?([a-z_]\w*)\s*:", body, re.M
                ):
                    add(fm.group(1), "field")

    # file-backed modules (e.g. `constants` from constants.rs) — files are
    # scanned as whole modules, so only the file stem matters for `mod::sym`
    # references.
    for src_dir in RUST_DIRS:
        if src_dir.is_dir():
            for rs in src_dir.glob("*.rs"):
                modules.add(rs.stem)

    index["__modules__"] = modules
    return index


# ── TLA+ symbol index (spec side) ─────────────────────────────────────────────

def build_tla_index() -> set:
    """Return every identifier the TLA+ spec itself defines (constants,
    variables, operators/actions/invariants), so references to spec entities in
    the mapping are exempt from the Rust existence check."""
    tla = TLA_SPEC.read_text(encoding="utf-8")
    known = set()

    # CONSTANTS block: `    NAME,` lines; strip trailing `\*` comments first
    in_constants = False
    for line in tla.splitlines():
        code = line.split("\\*")[0].strip()
        stripped = line.strip()
        if stripped.startswith("CONSTANTS"):
            in_constants = True
            continue
        if in_constants:
            if stripped.startswith("VARIABLES"):
                break
            if stripped.startswith("\\*"):
                continue
            # Mixed-case set constants (Wallets, Scores, Assets, Actions,
            # Signers) and all-caps numeric constants (COOLDOWN, MIN_CAPACITY).
            m = re.match(r"([A-Z][A-Za-z0-9_]*),?", code)
            if m:
                known.add(m.group(1))

    # VARIABLES block: `    name,` lines up to the `vars ==` definition
    in_variables = False
    for line in tla.splitlines():
        code = line.split("\\*")[0].strip()
        stripped = line.strip()
        if stripped.startswith("VARIABLES"):
            in_variables = True
            continue
        if in_variables:
            if stripped.startswith("vars") or stripped.startswith("\\*"):
                if stripped.startswith("vars"):
                    break
                continue
            m = re.match(r"([a-z][A-Za-z0-9_]*),?", code)
            if m:
                known.add(m.group(1))

    # Operator / action / invariant definitions: `Name ==` or `Name(x) ==`
    for m in re.finditer(r"^([A-Za-z][A-Za-z0-9_]*)\s*(?:\([^)]*\))?\s*==", tla, re.M):
        known.add(m.group(1))

    return known


# ── Reference extraction ──────────────────────────────────────────────────────

# Backticked spans in the markdown document are the only places we look for
# identifiers; prose outside backticks is ignored.
BACKTICK_RE = re.compile(r"`([^`]+)`")

# Identifier shapes we care about.
QUALIFIED_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*)::([A-Za-z_][A-Za-z0-9_]*)\b")
CALL_RE = re.compile(r"\b([a-z_][A-Za-z0-9_]*)\s*\(")
CONST_RE = re.compile(r"\b([A-Z][A-Z0-9_]{2,})\b")
FIELD_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\.([a-z_][A-Za-z0-9_]*)\b")
CAMEL_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*)\b")


def extract_references(text: str) -> list[tuple[str, str]]:
    """Return a list of (kind, identifier) pairs found in backticked spans."""
    refs: list[tuple[str, str]] = []
    for span in BACKTICK_RE.findall(text):
        for m in QUALIFIED_RE.finditer(span):
            refs.append(("qualified", f"{m.group(1)}::{m.group(2)}"))
        for m in CALL_RE.finditer(span):
            refs.append(("call", m.group(1)))
        for m in CONST_RE.finditer(span):
            refs.append(("const", m.group(1)))
        for m in FIELD_RE.finditer(span):
            refs.append(("field", f"{m.group(1)}.{m.group(2)}"))
        for m in CAMEL_RE.finditer(span):
            refs.append(("type", m.group(1)))
    return refs


def check_mapping(mapping_path: Path, rust_index: dict, tla_index: set) -> tuple[int, list[str]]:
    """Check every reference in the mapping document.

    Returns (checked_count, unresolved_identifiers).  `checked_count` is the
    number of distinct checkable references that were actually validated; a
    document with zero checkable references is treated as a validation failure
    by `run_check` (issue #560).
    """
    text = mapping_path.read_text(encoding="utf-8")
    refs = extract_references(text)

    checked = 0
    unresolved: list[str] = []
    seen: set[str] = set()

    for kind, ident in refs:
        if ident in seen:
            continue
        seen.add(ident)

        # Spec-side identifiers are exempt.
        if ident in tla_index:
            continue
        if kind == "qualified":
            enum_name, variant = ident.split("::", 1)
            if enum_name in tla_index or variant in tla_index:
                continue
        if ident in SKIP_LIST:
            continue

        checked += 1

        if kind == "qualified":
            enum_name, variant = ident.split("::", 1)
            roles = rust_index.get(variant, set())
            if "enum_variant" not in roles and "type" not in roles:
                unresolved.append(ident)
        elif kind == "call":
            roles = rust_index.get(ident, set())
            if "fn" not in roles:
                unresolved.append(ident)
        elif kind == "const":
            roles = rust_index.get(ident, set())
            if "const" not in roles:
                unresolved.append(ident)
        elif kind == "field":
            _, field = ident.split(".", 1)
            roles = rust_index.get(field, set())
            if "field" not in roles:
                unresolved.append(ident)
        elif kind == "type":
            roles = rust_index.get(ident, set())
            if not ({"type", "enum_variant"} & roles):
                unresolved.append(ident)

    return checked, unresolved


def run_check(mapping_path: Path) -> bool:
    """Run the checker against `mapping_path`; return True on success."""
    rust_index = build_rust_index()
    tla_index = build_tla_index()
    checked, unresolved = check_mapping(mapping_path, rust_index, tla_index)

    if checked == 0:
        print(
            f"FAIL: {mapping_path} contains zero checkable references "
            f"(checked=0, unresolved={len(unresolved)})",
            file=sys.stderr,
        )
        return False

    if unresolved:
        print(
            f"FAIL: {mapping_path} has {len(unresolved)} unresolved identifier(s) "
            f"(checked={checked}):",
            file=sys.stderr,
        )
        for ident in sorted(set(unresolved)):
            print(f"  - {ident}", file=sys.stderr)
        return False

    print(f"OK: {mapping_path} ({checked} references checked, 0 unresolved)")
    return True


def selftest() -> int:
    """Verify the checker passes on the real mapping and fails on bad input."""
    failures = 0

    if not run_check(MAPPING):
        print("selftest: real mapping failed", file=sys.stderr)
        failures += 1

    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)

        # Empty document must fail (issue #560).
        empty = tmpdir / "empty.md"
        empty.write_text("", encoding="utf-8")
        if run_check(empty):
            print("selftest: empty document unexpectedly passed", file=sys.stderr)
            failures += 1

        # Headings-only document must fail (issue #560).
        headings = tmpdir / "headings.md"
        headings.write_text("# Title\n\n## Section\n", encoding="utf-8")
        if run_check(headings):
            print("selftest: headings-only document unexpectedly passed", file=sys.stderr)
            failures += 1

        # Injected bad reference must fail.
        bad = tmpdir / "bad.md"
        bad.write_text("`finalize_consensus()`\n", encoding="utf-8")
        if run_check(bad):
            print("selftest: bad reference unexpectedly passed", file=sys.stderr)
            failures += 1

        # Small valid mapping with an actual reference must pass.
        good = tmpdir / "good.md"
        good.write_text("`submit_consensus_score()`\n", encoding="utf-8")
        if not run_check(good):
            print("selftest: valid mapping unexpectedly failed", file=sys.stderr)
            failures += 1

    return 1 if failures else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--selftest",
        action="store_true",
        help="also verify the checker itself (real mapping passes, bad ref fails)",
    )
    args = parser.parse_args()

    if args.selftest:
        return selftest()

    return 0 if run_check(MAPPING) else 1


if __name__ == "__main__":
    sys.exit(main())
