#!/usr/bin/env bash
# Run the 4 required tests in a row, each from a known state, and print a
# summary table. Takes about 9 minutes.
#
#   reset_all -> Test A -> Test C -> Test B -> reset_all -> Test D -> reset_all
#
# Why this order: A and C leave the platform normal, B and D leave db2 as the
# primary, so D needs a fresh reset first. The last reset leaves a clean,
# normal platform behind (ready for the demo).
#
# Usage:  ./tests/run_all.sh        (output also in evidence/run_all.txt)

cd "$(dirname "$0")/.."
exec > >(tee evidence/run_all.txt) 2>&1
echo "Run all tests: $(date '+%Y-%m-%d %H:%M:%S') on $(cat /etc/redhat-release)"

# reset   rebuild from zero; stop everything if that fails
reset() {
    echo
    echo "################ ./scripts/reset_all.sh ################"
    ./scripts/reset_all.sh || { echo "reset_all.sh FAILED, stopping."; exit 1; }
}

# run_test <letter> <script>   run one test, remember PASS/FAIL and its summary
declare -A RESULT SUMMARY
run_test() {
    echo
    echo "################ Test $1: ./tests/$2 ################"
    if ./tests/"$2"; then RESULT[$1]=PASS; else RESULT[$1]=FAIL; fi
    # The last line of each test starts with "SUMMARY: PASS - <numbers>".
    SUMMARY[$1]="$(grep '^SUMMARY:' "evidence/${2%.sh}.txt" | tail -1 | sed 's/^SUMMARY: [A-Z]* - //')"
}

start_s="$(date +%s)"
reset
run_test A test_a_app_failure.sh
run_test C test_c_distribution.sh
run_test B test_b_db_failover.sh
reset
run_test D test_d_consistency.sh
reset

echo
echo "################ Summary ($(( ($(date +%s) - start_s) / 60 )) min) ################"
printf "%-5s %-6s %s\n" "Test" "Result" "Measured"
for t in A B C D; do
    printf "%-5s %-6s %s\n" "$t" "${RESULT[$t]}" "${SUMMARY[$t]}"
done

for t in A B C D; do
    [ "${RESULT[$t]}" = "PASS" ] || { echo; echo "Some tests FAILED."; exit 1; }
done
echo
echo "All 4 tests PASSED."
