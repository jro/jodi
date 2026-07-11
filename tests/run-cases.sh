#!/usr/bin/env bash
# Drive one or more test cases sequentially.
#
# Usage:
#   tests/run-cases.sh                    # run all cases under tests/cases/
#   tests/run-cases.sh bios-mirror        # run named case(s)
#   tests/run-cases.sh bios-mirror uefi-mirror
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CASES_DIR="$SCRIPT_DIR/cases"

log() { echo "[cases] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

declare -a cases=()
if [[ $# -eq 0 ]]; then
    while IFS= read -r f; do
        cases+=("$(basename "$f" .sh)")
    done < <(find "$CASES_DIR" -maxdepth 1 -type f -name '*.sh' ! -name '_*' | sort)
else
    cases=("$@")
fi

[[ ${#cases[@]} -gt 0 ]] || die "no cases found"

declare -a passed=() failed=()
for c in "${cases[@]}"; do
    script="$CASES_DIR/${c}.sh"
    [[ -x "$script" || -f "$script" ]] || die "no such case: $c (expected $script)"

    log "=== Running case: $c ==="
    if bash "$script"; then
        passed+=("$c")
        log "=== PASS: $c ==="
    else
        failed+=("$c")
        log "=== FAIL: $c ==="
    fi
done

echo ""
echo "=========================================="
echo "Cases passed: ${#passed[@]}  ${passed[*]:-}"
echo "Cases failed: ${#failed[@]}  ${failed[*]:-}"
echo "=========================================="
[[ ${#failed[@]} -eq 0 ]]
