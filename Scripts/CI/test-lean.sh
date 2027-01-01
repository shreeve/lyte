#!/bin/bash
# Checks the Lean models in lean/ and holds the Swift to them: builds every
# proof, re-checks the compiled proofs with leanchecker, then replays the
# models' traces through the real Swift. Needs elan (Lean's toolchain manager);
# the version is lean/lean-toolchain.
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
# compare MODEL VARIABLE SUITE [PACKAGE]: writes the model's traces and replays
# them in PACKAGE's tests (Wire's unless named).
compare() {
    local package="${4:-Wire}"
    (cd lean && lake env lean --run "$1.lean") > "$work/$1"
    [[ -s "$work/$1" ]] || fail "$1 wrote no traces"
    env "$2=$work/$1" swift test --package-path "$package" \
        --scratch-path "$package/.build" \
        -Xswiftc -warnings-as-errors --filter "$3" \
        > "$work/swift.log" 2>&1 \
        || { tail -40 "$work/swift.log"; fail "Swift differs from $1"; }
    grep -q 'Executed 1 test, with 0 failures' "$work/swift.log" \
        || { tail -40 "$work/swift.log"; fail "$3 did not run"; }
    echo "$3: $(wc -l < "$work/$1" | tr -d ' ') trace lines"
}
compare TransportCases LYTE_LEAN_TRANSPORT_CASES LeanTransportTests
compare ArqCases LYTE_LEAN_ARQ_CASES LeanArqTests
compare FreezeCases LYTE_LEAN_FREEZE_CASES LeanFreezeTests Host
compare PathCases LYTE_LEAN_PATH_CASES LeanPathTests Host
compare RoamCases LYTE_LEAN_ROAM_CASES LeanRoamTests Client
compare OneShotCases LYTE_LEAN_ONE_SHOT_CASES LeanOneShotTests
compare NegotiationCases LYTE_LEAN_NEGOTIATION_CASES LeanNegotiationTests
compare SetupCases LYTE_LEAN_SETUP_CASES LeanSetupTests SystemTests
compare GeometryCases LYTE_LEAN_GEOMETRY_CASES LeanGeometryTests
compare AssemblyCases LYTE_LEAN_ASSEMBLY_CASES LeanAssemblyTests
compare RepairCases LYTE_LEAN_REPAIR_CASES LeanRepairTests Client
compare KeyframeCases LYTE_LEAN_KEYFRAME_CASES LeanKeyframeTests Client
compare LedgerCases LYTE_LEAN_LEDGER_CASES LeanLedgerTests SystemTests

echo "Lean gate PASSED"
