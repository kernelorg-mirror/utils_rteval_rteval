#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright 2026 John Kacur <jkacur@redhat.com>
#
# test-cpusets.sh - Automated testing for rteval cpuset integration
#
# Note: 'set -e' is intentionally NOT used here. This suite tracks results
# via the TESTS_FAILED counter and decides its exit code in main(). It also
# runs commands that are expected to fail (e.g. the isolcpus validation
# tests) and calls 'wait' on backgrounded rteval processes that may exit
# non-zero; under 'set -e' any of those would abort the whole run.

# Detect rteval-cmd location. This script lives in tests/cpusets/, so the
# repository root is two levels up, but also handle being run from the repo
# root or an adjacent directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -x "$SCRIPT_DIR/rteval-cmd" ]; then
    RTEVAL_CMD="$SCRIPT_DIR/rteval-cmd"
elif [ -x "$SCRIPT_DIR/../rteval-cmd" ]; then
    RTEVAL_CMD="$SCRIPT_DIR/../rteval-cmd"
elif [ -x "$SCRIPT_DIR/../../rteval-cmd" ]; then
    RTEVAL_CMD="$SCRIPT_DIR/../../rteval-cmd"
else
    echo "ERROR: Cannot find rteval-cmd"
    exit 1
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Test duration (short for quick testing)
TEST_DURATION="10s"

# Log file - keep test artifacts under tests/logs/ (this script lives in
# tests/cpusets/) so they are out of the repo root and easy to clean up.
LOG_DIR="$SCRIPT_DIR/../logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/test-cpusets-$(date +%Y%m%d-%H%M%S).log"

# Helper functions
print_header() {
    echo -e "\n${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}\n"
}

print_test() {
    echo -e "${YELLOW}Test $TESTS_RUN: $1${NC}"
}

print_pass() {
    echo -e "${GREEN}✅ PASS${NC}: $1"
    ((TESTS_PASSED++)) || true
}

print_fail() {
    echo -e "${RED}❌ FAIL${NC}: $1"
    ((TESTS_FAILED++)) || true
}

print_info() {
    echo -e "${BLUE}ℹ${NC}  $1"
}

check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo -e "${RED}ERROR: This script must be run as root${NC}"
        exit 1
    fi
}

check_cgroup_v2() {
    if ! grep -q cgroup2 /proc/mounts; then
        echo -e "${RED}ERROR: cgroup v2 not mounted${NC}"
        exit 1
    fi
}

check_cpuset_controller() {
    if ! grep -q cpuset /sys/fs/cgroup/cgroup.controllers; then
        echo -e "${RED}ERROR: cpuset controller not available${NC}"
        exit 1
    fi
}

cleanup_cpusets() {
    # Force cleanup any leftover cpusets
    for d in /sys/fs/cgroup/rteval_*/; do
        if [ -d "$d" ]; then
            # Move processes to root
            while read pid; do
                echo "$pid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null || true
            done < "${d}cgroup.procs"
            # Remove directory
            rmdir "$d" 2>/dev/null || true
        fi
    done
}

check_no_cpusets() {
    if ls /sys/fs/cgroup/rteval_* &>/dev/null; then
        return 1
    fi
    return 0
}

check_cpuset_exists() {
    local name=$1
    [ -d "/sys/fs/cgroup/$name" ]
}

check_cpuset_cpus() {
    local name=$1
    local expected=$2
    local actual=$(cat "/sys/fs/cgroup/$name/cpuset.cpus" 2>/dev/null)
    [ "$actual" = "$expected" ]
}

check_cpuset_partition() {
    local name=$1
    local expected=$2
    local actual=$(cat "/sys/fs/cgroup/$name/cpuset.cpus.partition" 2>/dev/null)
    [ "$actual" = "$expected" ]
}

check_cpuset_has_procs() {
    local name=$1
    local count=$(cat "/sys/fs/cgroup/$name/cgroup.procs" 2>/dev/null | wc -l)
    [ "$count" -gt 0 ]
}

_collapse_cpus() {
    # Collapse sorted integer args into kernel cpuset form,
    # e.g. "6 7 8 10" -> "6-8,10". Matches how the kernel stores cpuset.cpus,
    # so string comparisons in check_cpuset_cpus() succeed.
    local out="" start="" prev="" c
    for c in "$@"; do
        if [ -z "$start" ]; then
            start=$c; prev=$c
        elif [ "$c" -eq $((prev + 1)) ]; then
            prev=$c
        else
            if [ "$start" = "$prev" ]; then out+="${out:+,}$start"; else out+="${out:+,}$start-$prev"; fi
            start=$c; prev=$c
        fi
    done
    if [ -n "$start" ]; then
        if [ "$start" = "$prev" ]; then out+="${out:+,}$start"; else out+="${out:+,}$start-$prev"; fi
    fi
    echo "$out"
}

get_test_cpus() {
    # Return three disjoint CPU groups "housekeeping measurement loads", chosen
    # from the CPUs actually usable by cgroup cpusets (cpuset.cpus.effective).
    # CPUs held in another isolated partition -- e.g. intel_lpmd's "lpm"
    # partition, or isolcpus= -- are absent from that set and cannot form an
    # rteval isolated partition, so hardcoding CPU numbers would spuriously fail.
    local effective
    effective=$(cat /sys/fs/cgroup/cpuset.cpus.effective 2>/dev/null)
    [ -n "$effective" ] || effective=$(cat /sys/devices/system/cpu/online)

    # Expand "6-15" / "0-3,8-11" into a sorted CPU list
    local -a pool=()
    local part lo hi i old_ifs="$IFS"
    IFS=','
    for part in $effective; do
        if [[ "$part" == *-* ]]; then
            lo=${part%-*}; hi=${part#*-}
            for ((i = lo; i <= hi; i++)); do pool+=("$i"); done
        else
            pool+=("$part")
        fi
    done
    IFS="$old_ifs"

    local n=${#pool[@]}
    if [ "$n" -ge 6 ]; then
        echo "$(_collapse_cpus "${pool[0]}" "${pool[1]}") $(_collapse_cpus "${pool[2]}" "${pool[3]}") $(_collapse_cpus "${pool[4]}" "${pool[5]}")"
    elif [ "$n" -ge 4 ]; then
        echo "$(_collapse_cpus "${pool[0]}") $(_collapse_cpus "${pool[1]}" "${pool[2]}") $(_collapse_cpus "${pool[3]}")"
    else
        echo "${pool[0]:-0} ${pool[0]:-0} ${pool[0]:-0}"
    fi
}

# Test functions
test_prerequisites() {
    ((TESTS_RUN++)) || true
    print_test "Prerequisites Check"

    local all_good=true

    # Check root
    if [ "$EUID" -eq 0 ]; then
        print_info "Running as root: OK"
    else
        print_fail "Not running as root"
        all_good=false
    fi

    # Check cgroup v2
    if grep -q cgroup2 /proc/mounts; then
        print_info "cgroup v2 mounted: OK"
    else
        print_fail "cgroup v2 not mounted"
        all_good=false
    fi

    # Check cpuset controller
    if grep -q cpuset /sys/fs/cgroup/cgroup.controllers; then
        print_info "cpuset controller available: OK"
    else
        print_fail "cpuset controller not available"
        all_good=false
    fi

    # Check CPU count
    local cpus=$(nproc)
    print_info "Available CPUs: $cpus"
    if [ "$cpus" -lt 4 ]; then
        print_info "WARNING: Less than 4 CPUs, some tests may not be meaningful"
    fi

    if [ "$all_good" = true ]; then
        print_pass "All prerequisites met"
    else
        print_fail "Prerequisites not met"
        exit 1
    fi
}

test_same_cpus_no_housekeeping() {
    ((TESTS_RUN++)) || true
    print_test "Same CPUs - Overlap Handling (isolated fails, --measurement-member works)"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')

    local all_good=true

    # Flavor A: overlap with the default isolated measurement partition must
    # fail early, because isolating those CPUs would leave the taskset loads
    # with nowhere to run.
    print_info "Running (expect early exit): $RTEVAL_CMD --cpusets --measurement-cpulist $msr_cpus --loads-cpulist $msr_cpus -d $TEST_DURATION"
    if timeout 60s $RTEVAL_CMD --cpusets --measurement-cpulist "$msr_cpus" --loads-cpulist "$msr_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1; then
        print_fail "rteval succeeded, but overlap with an isolated measurement partition should fail early"
        all_good=false
    else
        print_info "rteval exited non-zero on overlap: OK"
        if grep -q -- "--measurement-member" "$LOG_FILE" 2>/dev/null; then
            print_info "Error message points to --measurement-member: OK"
        else
            print_fail "Overlap error message missing guidance"
            all_good=false
        fi
    fi

    cleanup_cpusets

    # Flavor B: the same overlap with --measurement-member co-locates loads and
    # measurement on a member partition and succeeds.
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --measurement-member --measurement-cpulist $msr_cpus --loads-cpulist $msr_cpus -d $TEST_DURATION"
    timeout 60s $RTEVAL_CMD --cpusets --measurement-member --measurement-cpulist "$msr_cpus" --loads-cpulist "$msr_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    if check_cpuset_partition "rteval_measurement" "member"; then
        print_info "Partition type is 'member': OK"
    else
        print_fail "Partition type is not 'member'"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with --measurement-member: OK"
    else
        print_fail "rteval exited $rc with --measurement-member (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Same-CPU overlap handling test"
    else
        print_fail "Same-CPU overlap handling test"
    fi
}

test_different_cpus_no_housekeeping() {
    ((TESTS_RUN++)) || true
    print_test "Different CPUs - No Housekeeping (Measurement Cpuset Only)"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')
    local load_cpus=$(echo $cpus | awk '{print $3}')

    print_info "Running: $RTEVAL_CMD --cpusets --measurement-cpulist $msr_cpus --loads-cpulist $load_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --measurement-cpulist "$msr_cpus" --loads-cpulist "$load_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    local all_good=true

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    if ! check_cpuset_exists "rteval_loads"; then
        print_info "No rteval_loads cpuset (loads use taskset): OK"
    else
        print_fail "Unexpected rteval_loads cpuset found"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_measurement" "$msr_cpus"; then
        print_info "Measurement CPU assignment correct: OK"
    else
        print_fail "Measurement CPU assignment incorrect"
        all_good=false
    fi

    if check_cpuset_partition "rteval_measurement" "isolated"; then
        print_info "Partition type is 'isolated': OK"
    else
        print_fail "Partition type is not 'isolated'"
        all_good=false
    fi

    wait $rteval_pid
    sleep 1

    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Measurement cpuset test (different CPUs)"
    else
        print_fail "Measurement cpuset test (different CPUs)"
    fi
}

test_with_housekeeping() {
    ((TESTS_RUN++)) || true
    print_test "With Housekeeping - Different CPUs (Two Cpusets)"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local hk_cpus=$(echo $cpus | awk '{print $1}')
    local msr_cpus=$(echo $cpus | awk '{print $2}')
    local load_cpus=$(echo $cpus | awk '{print $3}')

    print_info "Running: $RTEVAL_CMD --cpusets --housekeeping $hk_cpus --measurement-cpulist $msr_cpus --loads-cpulist $load_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --housekeeping "$hk_cpus" --measurement-cpulist "$msr_cpus" --loads-cpulist "$load_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    local all_good=true

    if check_cpuset_exists "rteval_housekeeping"; then
        print_info "rteval_housekeeping cpuset created: OK"
    else
        print_fail "rteval_housekeeping cpuset not created"
        all_good=false
    fi

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    if ! check_cpuset_exists "rteval_loads"; then
        print_info "No rteval_loads cpuset (loads use taskset): OK"
    else
        print_fail "Unexpected rteval_loads cpuset found"
        all_good=false
    fi

    if check_cpuset_has_procs "rteval_housekeeping"; then
        print_info "System tasks migrated to housekeeping: OK"
    else
        print_fail "No tasks in housekeeping cpuset"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_housekeeping" "$hk_cpus"; then
        print_info "Housekeeping CPU assignment correct: OK"
    else
        print_fail "Housekeeping CPU assignment incorrect"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_measurement" "$msr_cpus"; then
        print_info "Measurement CPU assignment correct: OK"
    else
        print_fail "Measurement CPU assignment incorrect"
        all_good=false
    fi

    wait $rteval_pid
    sleep 1

    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Housekeeping and measurement cpusets test"
    else
        print_fail "Housekeeping and measurement cpusets test"
    fi
}

test_housekeeping_without_isolcpus() {
    ((TESTS_RUN++)) || true
    print_test "Housekeeping Without isolcpus (New Capability)"

    cleanup_cpusets

    # Check if system has isolcpus
    local isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null || echo "")
    print_info "System isolated CPUs: ${isolated:-none}"

    local cpus=$(get_test_cpus)
    local hk_cpus=$(echo $cpus | awk '{print $1}')

    local all_good=true

    # Flavor A: with only --housekeeping, measurement and loads both default to
    # the non-housekeeping CPUs, so the isolated measurement partition overlaps
    # the loads and rteval must fail early.
    print_info "Running (expect early exit): $RTEVAL_CMD --cpusets --housekeeping $hk_cpus -d $TEST_DURATION"
    if timeout 60s $RTEVAL_CMD --cpusets --housekeeping "$hk_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1; then
        print_fail "rteval succeeded, but default overlap with an isolated measurement partition should fail early"
        all_good=false
    else
        print_info "rteval exited non-zero on default overlap: OK"
    fi

    cleanup_cpusets

    # Flavor B: adding --measurement-member co-locates loads and measurement on
    # the non-housekeeping CPUs, so housekeeping without isolcpus succeeds.
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --housekeeping $hk_cpus --measurement-member -d $TEST_DURATION"
    timeout 60s $RTEVAL_CMD --cpusets --housekeeping "$hk_cpus" --measurement-member -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_housekeeping"; then
        print_info "rteval_housekeeping cpuset created (no isolcpus required): OK"
    else
        print_fail "rteval_housekeeping cpuset not created"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_housekeeping" "$hk_cpus"; then
        print_info "Housekeeping CPU assignment correct: OK"
    else
        print_fail "Housekeeping CPU assignment incorrect"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with housekeeping + --measurement-member: OK"
    else
        print_fail "rteval exited $rc (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Housekeeping without isolcpus test"
    else
        print_fail "Housekeeping without isolcpus test"
    fi
}

test_backward_compatibility() {
    ((TESTS_RUN++)) || true
    print_test "Backward Compatibility (WITHOUT --cpusets)"

    cleanup_cpusets

    print_info "Running: $RTEVAL_CMD -d $TEST_DURATION (no --cpusets flag)"

    timeout 60s $RTEVAL_CMD -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    local all_good=true

    if check_no_cpusets; then
        print_info "No cpusets created: OK"
    else
        print_fail "Cpusets created when they shouldn't be"
        all_good=false
        cleanup_cpusets
    fi

    wait $rteval_pid

    if [ "$all_good" = true ]; then
        print_pass "Backward compatibility test"
    else
        print_fail "Backward compatibility test"
    fi
}

test_noload_skips_overlap_check() {
    ((TESTS_RUN++)) || true
    print_test "Overlap Check Skipped with --noload"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')

    local all_good=true

    # With --noload only the measurement runs, but the load cpulist still
    # defaults to all online CPUs, so measurement and loads overlap. The overlap
    # guard must be skipped (not rtevcfg.noload); regressing that gate would make
    # this exit non-zero.
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --noload --measurement-cpulist $msr_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --noload --measurement-cpulist "$msr_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with --noload despite overlapping cpulists: OK"
    else
        print_fail "rteval exited $rc with --noload (expected 0; overlap check should be skipped)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "--noload overlap-skip test"
    else
        print_fail "--noload overlap-skip test"
    fi
}

test_onlyload_no_measurement_cpuset() {
    ((TESTS_RUN++)) || true
    print_test "No Measurement Cpuset with --onlyload"

    cleanup_cpusets

    local all_good=true

    # With --onlyload no measurement runs, so the overlap check is skipped and no
    # rteval_measurement cpuset should be created (loads use taskset).
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --onlyload -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --onlyload -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_measurement"; then
        print_fail "rteval_measurement cpuset created, but --onlyload runs no measurement"
        all_good=false
    else
        print_info "No rteval_measurement cpuset created: OK"
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with --onlyload: OK"
    else
        print_fail "rteval exited $rc with --onlyload (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "--onlyload no-measurement-cpuset test"
    else
        print_fail "--onlyload no-measurement-cpuset test"
    fi
}

test_loads_cpuset_requires_cpusets() {
    ((TESTS_RUN++)) || true
    print_test "--loads-cpuset Requires --cpusets"

    cleanup_cpusets

    local all_good=true

    # --loads-cpuset is meaningless without --cpusets (no cpuset infrastructure
    # to confine the loads into), so it must be rejected early.
    print_info "Running (expect early exit): $RTEVAL_CMD --loads-cpuset -d $TEST_DURATION"
    if timeout 60s $RTEVAL_CMD --loads-cpuset -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1; then
        print_fail "rteval succeeded, but --loads-cpuset without --cpusets should fail early"
        all_good=false
    else
        print_info "rteval exited non-zero without --cpusets: OK"
        if grep -q -- "--loads-cpuset requires --cpusets" "$LOG_FILE" 2>/dev/null; then
            print_info "Error message points to --cpusets: OK"
        else
            print_fail "Validation error message missing guidance"
            all_good=false
        fi
    fi

    if [ "$all_good" = true ]; then
        print_pass "--loads-cpuset requires --cpusets test"
    else
        print_fail "--loads-cpuset requires --cpusets test"
    fi
}

test_loads_cpuset_member_partition() {
    ((TESTS_RUN++)) || true
    print_test "--loads-cpuset Creates rteval_loads Member Partition"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')
    local load_cpus=$(echo $cpus | awk '{print $3}')

    local all_good=true

    # With --loads-cpuset (and disjoint measurement/load CPUs so the default
    # isolated measurement partition doesn't overlap the loads), rteval creates
    # an rteval_loads cpuset as a member partition and confines the loads to it.
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --loads-cpuset --measurement-cpulist $msr_cpus --loads-cpulist $load_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --loads-cpuset --measurement-cpulist "$msr_cpus" --loads-cpulist "$load_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_loads"; then
        print_info "rteval_loads cpuset created: OK"
    else
        print_fail "rteval_loads cpuset not created"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_loads" "$load_cpus"; then
        print_info "Loads CPU assignment correct: OK"
    else
        print_fail "Loads CPU assignment incorrect"
        all_good=false
    fi

    # Loads must be a member partition so their CPUs stay in the root cgroup's
    # effective set (the main rteval process, left in root, still has CPUs).
    if check_cpuset_partition "rteval_loads" "member"; then
        print_info "Loads partition type is 'member': OK"
    else
        print_fail "Loads partition type is not 'member'"
        all_good=false
    fi

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with --loads-cpuset: OK"
    else
        print_fail "rteval exited $rc with --loads-cpuset (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "--loads-cpuset member partition test"
    else
        print_fail "--loads-cpuset member partition test"
    fi
}

test_loads_cpuset_skipped_with_noload() {
    ((TESTS_RUN++)) || true
    print_test "--loads-cpuset Skipped with --noload"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')

    local all_good=true

    # --noload runs no loads, so even with --loads-cpuset no rteval_loads cpuset
    # should be created (create_loads is gated on 'not rtevcfg.noload').
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --loads-cpuset --noload --measurement-cpulist $msr_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --loads-cpuset --noload --measurement-cpulist "$msr_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if ! check_cpuset_exists "rteval_loads"; then
        print_info "No rteval_loads cpuset with --noload: OK"
    else
        print_fail "rteval_loads cpuset created, but --noload runs no loads"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with --loads-cpuset --noload: OK"
    else
        print_fail "rteval exited $rc (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "--loads-cpuset skipped with --noload test"
    else
        print_fail "--loads-cpuset skipped with --noload test"
    fi
}

test_loads_cpuset_with_measurement_member_overlap() {
    ((TESTS_RUN++)) || true
    print_test "--loads-cpuset + --measurement-member on Overlapping CPUs (Two Member Cpusets)"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')

    local all_good=true

    # --measurement-member is the only safe way to overlap a loads cpuset with
    # the measurement cpuset: both become member partitions, which may share
    # CPUs (member partitions are not exclusive in cgroup v2). This exercises the
    # otherwise-untested state of two overlapping member cpusets existing at once.
    # The overlap guard is skipped because --measurement-member is set.
    print_info "Running (expect success): $RTEVAL_CMD --cpusets --measurement-member --loads-cpuset --measurement-cpulist $msr_cpus --loads-cpulist $msr_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --measurement-member --loads-cpuset --measurement-cpulist "$msr_cpus" --loads-cpulist "$msr_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    if check_cpuset_exists "rteval_loads"; then
        print_info "rteval_loads cpuset created: OK"
    else
        print_fail "rteval_loads cpuset not created"
        all_good=false
    fi

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    # Both cpusets share the same CPUs
    if check_cpuset_cpus "rteval_loads" "$msr_cpus"; then
        print_info "Loads CPU assignment matches shared CPUs: OK"
    else
        print_fail "Loads CPU assignment incorrect"
        all_good=false
    fi

    if check_cpuset_cpus "rteval_measurement" "$msr_cpus"; then
        print_info "Measurement CPU assignment matches shared CPUs: OK"
    else
        print_fail "Measurement CPU assignment incorrect"
        all_good=false
    fi

    # Both must be member partitions (overlap is only legal for member siblings)
    if check_cpuset_partition "rteval_loads" "member"; then
        print_info "Loads partition type is 'member': OK"
    else
        print_fail "Loads partition type is not 'member'"
        all_good=false
    fi

    if check_cpuset_partition "rteval_measurement" "member"; then
        print_info "Measurement partition type is 'member': OK"
    else
        print_fail "Measurement partition type is not 'member'"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with overlapping member cpusets: OK"
    else
        print_fail "rteval exited $rc (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "--loads-cpuset + --measurement-member overlap test"
    else
        print_fail "--loads-cpuset + --measurement-member overlap test"
    fi
}

test_cleanup_on_interrupt() {
    ((TESTS_RUN++)) || true
    print_test "Cleanup on Ctrl+C (Interrupt Handling)"

    cleanup_cpusets

    local cpus=$(get_test_cpus)
    local msr_cpus=$(echo $cpus | awk '{print $2}')
    local load_cpus=$(echo $cpus | awk '{print $3}')

    print_info "Running: $RTEVAL_CMD --cpusets --measurement-cpulist $msr_cpus --loads-cpulist $load_cpus -d 60s"
    print_info "Will send SIGINT after 3 seconds..."

    $RTEVAL_CMD --cpusets --measurement-cpulist "$msr_cpus" --loads-cpulist "$load_cpus" -d 60s >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 3

    # Send SIGINT (Ctrl+C)
    kill -INT $rteval_pid

    # Wait for cleanup
    wait $rteval_pid 2>/dev/null || true
    sleep 2

    if check_no_cpusets; then
        print_info "Cleanup after interrupt successful: OK"
        print_pass "Interrupt handling test"
    else
        print_fail "Cpusets not cleaned up after interrupt"
        cleanup_cpusets
    fi
}

test_measurement_run_on_isolcpus() {
    ((TESTS_RUN++)) || true
    print_test "Measurement Run on isolcpus Flag (disjoint loads)"

    cleanup_cpusets

    # Check if system has isolcpus
    local isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null || echo "")
    if [ -z "$isolated" ]; then
        print_info "SKIPPED: No isolcpus configured (requires boot parameter)"
        ((TESTS_PASSED++)) || true
        return 0
    fi

    print_info "System isolated CPUs: $isolated"

    # Confine loads to the non-isolated CPUs so measurement (isolcpus) and loads
    # are disjoint; the measurement cpuset can then stay an isolated partition
    # without colliding with the taskset loads.
    local repo_root=$(dirname "$RTEVAL_CMD")
    local load_cpus=$(PYTHONPATH="$repo_root" python3 -c "from rteval.cpulist_utils import CpuList, collapse_cpulist; online=CpuList(open('/sys/devices/system/cpu/online').read().strip()); print(collapse_cpulist(online.difference(CpuList('$isolated')).cpus))")

    if [ -z "$load_cpus" ]; then
        print_info "SKIPPED: no non-isolated CPUs available for loads"
        ((TESTS_PASSED++)) || true
        return 0
    fi

    print_info "Non-isolated load CPUs: $load_cpus"

    local all_good=true

    # Run with --measurement-run-on-isolcpus and --cpusets, loads confined to
    # the non-isolated CPUs so they don't overlap the isolated measurement cpuset
    print_info "Running: $RTEVAL_CMD --cpusets --measurement-run-on-isolcpus --loads-cpulist $load_cpus -d $TEST_DURATION"

    timeout 60s $RTEVAL_CMD --cpusets --measurement-run-on-isolcpus --loads-cpulist "$load_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    # Should create measurement cpuset
    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"

        local cpuset_cpus=$(cat /sys/fs/cgroup/rteval_measurement/cpuset.cpus 2>/dev/null)
        print_info "Measurement cpuset CPUs: $cpuset_cpus"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    # Measurement stays an isolated partition (disjoint from loads)
    if check_cpuset_partition "rteval_measurement" "isolated"; then
        print_info "Partition type is 'isolated': OK"
    else
        print_fail "Partition type is not 'isolated'"
        all_good=false
    fi

    wait $rteval_pid
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        print_info "rteval exited 0 with disjoint isolcpus measurement/loads: OK"
    else
        print_fail "rteval exited $rc (expected 0)"
        all_good=false
    fi

    sleep 1
    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Measurement run-on-isolcpus test"
    else
        print_fail "Measurement run-on-isolcpus test"
    fi
}

test_housekeeping_without_cpusets_requires_isolcpus() {
    ((TESTS_RUN++)) || true
    print_test "Housekeeping Requires isolcpus Without --cpusets"

    cleanup_cpusets

    # Check if system has isolcpus
    local isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null || echo "")
    if [ -z "$isolated" ]; then
        print_info "SKIPPED: No isolcpus configured (requires boot parameter)"
        ((TESTS_PASSED++)) || true
        return 0
    fi

    print_info "System isolated CPUs: $isolated"

    local cpus=$(get_test_cpus)
    local hk_cpus=$(echo $cpus | awk '{print $1}')

    # Try to run with housekeeping on non-isolated CPUs WITHOUT --cpusets
    # This should FAIL
    print_info "Running: $RTEVAL_CMD --housekeeping $hk_cpus -d $TEST_DURATION"
    print_info "Expected: Should fail because housekeeping CPUs not in isolcpus"

    if timeout 60s $RTEVAL_CMD --housekeeping "$hk_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1; then
        # If it succeeded, that's unexpected
        print_fail "rteval succeeded when it should have failed (housekeeping CPUs not in isolcpus)"
    else
        # Expected to fail
        print_info "rteval failed as expected (housekeeping requires isolcpus without --cpusets): OK"

        # Check the error message
        if grep -q "not in isolated CPUs" "$LOG_FILE" 2>/dev/null; then
            print_info "Correct error message about isolcpus: OK"
            print_pass "Housekeeping validation test"
        else
            print_fail "Failed but with unexpected error message"
        fi
    fi

    cleanup_cpusets
}

test_combining_isolcpus_and_cpusets() {
    ((TESTS_RUN++)) || true
    print_test "Combining isolcpus and --cpusets (Double Isolation)"

    cleanup_cpusets

    # Check if system has isolcpus
    local isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null || echo "")
    if [ -z "$isolated" ]; then
        print_info "SKIPPED: No isolcpus configured (requires boot parameter)"
        ((TESTS_PASSED++)) || true
        return 0
    fi

    print_info "System isolated CPUs: $isolated"

    local cpus=$(get_test_cpus)
    local hk_cpus=$(echo $cpus | awk '{print $1}')
    local msr_cpus="$isolated"  # Use actual isolated CPUs
    local load_cpus=$(echo $cpus | awk '{print $2}')  # Non-isolated

    print_info "Running: $RTEVAL_CMD --cpusets --housekeeping $hk_cpus --measurement-cpulist $msr_cpus --loads-cpulist $load_cpus -d $TEST_DURATION"
    print_info "Testing double-layer isolation: isolcpus + cpusets"

    timeout 60s $RTEVAL_CMD --cpusets --housekeeping "$hk_cpus" --measurement-cpulist "$msr_cpus" --loads-cpulist "$load_cpus" -d "$TEST_DURATION" >> "$LOG_FILE" 2>&1 &
    local rteval_pid=$!

    sleep 2

    local all_good=true

    if check_cpuset_exists "rteval_housekeeping"; then
        print_info "rteval_housekeeping cpuset created: OK"
    else
        print_fail "rteval_housekeeping cpuset not created"
        all_good=false
    fi

    if check_cpuset_exists "rteval_measurement"; then
        print_info "rteval_measurement cpuset created: OK"

        local cpuset_cpus=$(cat /sys/fs/cgroup/rteval_measurement/cpuset.cpus 2>/dev/null)
        print_info "Measurement cpuset CPUs: $cpuset_cpus (should be isolated CPUs)"
    else
        print_fail "rteval_measurement cpuset not created"
        all_good=false
    fi

    if ! check_cpuset_exists "rteval_loads"; then
        print_info "No rteval_loads cpuset (loads use taskset): OK"
    else
        print_fail "Unexpected rteval_loads cpuset found"
        all_good=false
    fi

    wait $rteval_pid
    sleep 1

    if check_no_cpusets; then
        print_info "Cleanup successful: OK"
    else
        print_fail "Cpusets not cleaned up"
        all_good=false
        cleanup_cpusets
    fi

    if [ "$all_good" = true ]; then
        print_pass "Double isolation (isolcpus + cpusets) test"
    else
        print_fail "Double isolation (isolcpus + cpusets) test"
    fi
}

# Main execution
main() {
    # Cleanup on exit/interrupt
    trap cleanup_cpusets EXIT INT TERM

    # Check prerequisites first (need root for cleanup)
    check_root
    check_cgroup_v2
    check_cpuset_controller

    # Clean up any leftover cpusets from previous runs
    cleanup_cpusets

    print_header "RTEVAL CPUSET INTEGRATION TEST SUITE"

    echo "Log file: $LOG_FILE"
    echo ""

    # Run tests
    test_prerequisites
    test_same_cpus_no_housekeeping
    test_different_cpus_no_housekeeping
    test_with_housekeeping
    test_housekeeping_without_isolcpus
    test_backward_compatibility
    test_noload_skips_overlap_check
    test_onlyload_no_measurement_cpuset
    test_loads_cpuset_requires_cpusets
    test_loads_cpuset_member_partition
    test_loads_cpuset_skipped_with_noload
    test_loads_cpuset_with_measurement_member_overlap
    test_cleanup_on_interrupt

    # Tests that require isolcpus (will skip if not available)
    test_measurement_run_on_isolcpus
    test_housekeeping_without_cpusets_requires_isolcpus
    test_combining_isolcpus_and_cpusets

    # Summary
    print_header "TEST SUMMARY"
    echo "Total tests run: $TESTS_RUN"
    echo -e "${GREEN}Passed: $TESTS_PASSED${NC}"
    echo -e "${RED}Failed: $TESTS_FAILED${NC}"
    echo ""
    echo "Log file: $LOG_FILE"

    if [ $TESTS_FAILED -eq 0 ]; then
        echo -e "${GREEN}✅ ALL TESTS PASSED${NC}"
        exit 0
    else
        echo -e "${RED}❌ SOME TESTS FAILED${NC}"
        exit 1
    fi
}

# Run main
main "$@"
