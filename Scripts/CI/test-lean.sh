#!/bin/bash
# Checks the Lean model in lean/ and holds the Swift transport to it: builds
# every proof, re-checks the compiled proofs with leanchecker, then replays
# the model's traces through the real NoiseTransport. Needs elan (Lean's
# toolchain manager); the version is lean/lean-toolchain.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
source Scripts/lib/assert.sh

command -v lake >/dev/null || fail "lake not found: brew install elan-init"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

echo "==> Lean proofs"
(cd lean && lake build && lake env leanchecker)
(cd lean && lake env lean Axioms.lean) > "$work/axioms"
cat "$work/axioms"
if grep -qE 'sorryAx|ofReduceBool|trustCompiler' "$work/axioms"; then
    fail "a theorem rests on more than Lean's standard axioms"
fi

echo "==> Swift against the model"
(cd lean && lake env lean --run TransportCases.lean) > "$work/transport-cases"
[[ -s "$work/transport-cases" ]] || fail "the model wrote no traces"
LYTE_LEAN_TRANSPORT_CASES="$work/transport-cases" \
    swift test --package-path Wire --scratch-path Wire/.build \
    -Xswiftc -warnings-as-errors --filter LeanTransportTests \
    > "$work/swift.log" 2>&1 || { tail -40 "$work/swift.log"; fail "Swift differs from the model"; }
grep -q 'Executed 1 test, with 0 failures' "$work/swift.log" \
    || { tail -40 "$work/swift.log"; fail "the comparison did not run"; }

echo "Lean gate PASSED ($(wc -l < "$work/transport-cases" | tr -d ' ') trace lines)"
