# The execution phase shared by ./test and the Nix integration check.
set -uo pipefail
zig_out=$1 rust_out=$2 abi_out=$3 luajit=$4 measure=$5

failures=0
TIMEFORMAT='   %R s elapsed, %U s user, %S s system'

fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

run_suite() {
    local label=$1
    shift
    echo "== $label"
    # The timeout is only a hang backstop; nothing here is judged on time.
    time timeout 600 "$@" || fail "$label"
}

ran=0
for exe in "$zig_out"/libexec/thunderstralloc/* "$rust_out"/libexec/thunderstralloc/* "$abi_out"/libexec/thunderstralloc/*; do
    [ -x "$exe" ] || { fail "missing test executable $exe"; continue; }
    run_suite "$(basename "$exe")" "$exe"
    ran=$((ran + 1))
done
# Zig library, runner, recorder, adapter and program replay; Rust library,
# runner, benchmark, two handoff drivers, lifetime, global and adapter tests; the
# C ABI consumer; on Linux, the malloc interposer.
expected=15
[ "$(uname -s)" = Linux ] && expected=16
[ "$ran" -ge "$expected" ] || fail "expected at least $expected test executables, ran $ran"

scratch=$(mktemp -d) || exit 1
trap 'rm -rf -- "${scratch:?}"' EXIT
run_suite "advisor" "$luajit" advisor/test.lua "$scratch"
for subject in system powcap; do
    run_suite "Rust handoff $subject" "$rust_out/bin/handoff-$subject" ring 2 128 8
done
run_suite "application measurement checks" bash apps/ground-truth-rustfmt --self-test
run_suite "competitive allocator comparison" bash apps/compare/test "$luajit" "$measure"

# Shared contract: every scenario through each language's public API.
# The timeout is only a hang backstop; nothing here is judged on time.
scenarios=(contract/scenarios/*.scn contract/*.vectors)
[ "${#scenarios[@]}" -gt 0 ] && [ -f "${scenarios[0]}" ] || fail "no contract scenarios found"
# The advisor generates class boundary checks for every cache. Compare
# its policy set with the benchmark before adding those scenarios.
"$rust_out/bin/thunderstralloc-bench" program-threadcached list |
    grep -Ev '^(system|native|recording)$' | sort > "$scratch/policies" || fail "list cache policies"
for file in "$scratch"/*.scn; do basename "$file" .scn; done | sort |
    diff -u "$scratch/policies" - || fail "advisor class coverage"
scenarios+=("$scratch"/*.scn)

# The Rust fixture's global control uses quarter64. Each worker must count
# its own timed requests, excluding warmup, just like the direct cache.
for policy in quarter64 threadcached; do
    BENCH_ONLY="$policy" "$rust_out/bin/thunderstralloc-bench" cpu 2 1 0 fixtures/traces/uniform-211.bin |
        awk -F, -v policy="$policy" '
            NF != 10 || $3 != policy || $5 != 2 || $6 != NR-1 || $7 != 16384 ||
            $8 <= 0 || $9 <= 0 || $9 + $10 != $7 { bad = 1 }
            { print $6, $9, $10 }
            END { exit (bad || NR != 2) }
        ' >"$scratch/$policy" || fail "Rust $policy timed counters"
done
cmp "$scratch/quarter64" "$scratch/threadcached" || fail "Rust thread cache counters"

contract() {
    local label=$1 exe=$2 log status passed
    echo "== $label"
    # Append to a file that already has content, as measurement scripts do:
    # a writer that writes by position would overwrite the first line.
    log="$scratch/${label// /-}.log"
    echo "sentinel" >"$log"
    time timeout 600 "$exe" "${scenarios[@]}" >>"$log" 2>/dev/null
    status=$?
    [ "$(head -1 "$log")" = sentinel ] || fail "$label overwrote output it was appending to"
    grep -v '^ok \|^sentinel$' "$log"
    passed=$(grep -c '^ok ' "$log")
    [ "$status" -eq 0 ] || fail "$label exited with status $status"
    [ "$passed" -eq "${#scenarios[@]}" ] || fail "$label passed $passed of ${#scenarios[@]} scenarios"
}
contract "zig contract" "$zig_out/bin/thunderstralloc-contract-zig"
contract "rust contract" "$rust_out/bin/thunderstralloc-contract"

# Recording adapters: each replays the same traces through its adapter and
# checks its counters against the trace itself; the two exports must then
# be identical, byte for byte (each line carries a hash of one export).
record_traces=(fixtures/traces/phase-211.bin fixtures/traces/log2048-211.bin fixtures/traces/uniform-211.bin)
echo "== recording adapters"
time {
    zig_rec=$(timeout 600 "$zig_out/bin/thunderstralloc-bench-zig" record "${record_traces[@]}") || fail "zig record mode"
    rust_rec=$(timeout 600 "$rust_out/bin/thunderstralloc-bench" record "${record_traces[@]}") || fail "rust record mode"
}
echo "$zig_rec"
[ "$(grep -c . <<<"$zig_rec")" -eq "${#record_traces[@]}" ] || fail "zig record mode printed no line for some trace"
[ "$zig_rec" = "$rust_rec" ] || { fail "zig and rust recordings differ"; diff <(echo "$zig_rec") <(echo "$rust_rec") >&2; }

# The advisor end to end: export a recording, then advise on it with each
# language's replay. Outcomes depend on the host, so only a decision is
# required, never a particular one.
echo "== advisor end to end"
"$zig_out/bin/thunderstralloc-bench-zig" record --export "$scratch" fixtures/traces/uniform-211.bin >/dev/null || fail "export a recording"
run_suite "Rust allocation paths" bash bench/rustfmt-paths --self-test "$luajit" "$rust_out/bin/thunderstralloc-bench" "$scratch/uniform-211.tsa"
run_suite "ThreadCached advisor" bash advisor/test-threadcached "$luajit" "$rust_out/bin/thunderstralloc-bench" "$scratch/uniform-211.tsa"
for lang in zig rust; do
    if [ "$lang" = zig ]; then bench="$zig_out/bin/thunderstralloc-bench-zig"; else bench="$rust_out/bin/thunderstralloc-bench"; fi
    report=$(timeout 600 "$luajit" advisor/advise --lang "$lang" --bench "$bench" --rounds 3 --passes 1 "$scratch/uniform-211.tsa") || fail "advise with $lang replay"
    grep -E '^Outcome: (recommend|stay-native|abstain)' <<<"$report" || fail "advise with $lang replay printed no decision"
    grep -q '^Recording cost on this host' <<<"$report" || fail "advise with $lang replay printed no recording cost"
    if [ "$lang" = rust ]; then
        grep -q 'direct Cache.*ThreadCached' <<<"$report" || fail "Rust report omitted the allocator path"
    elif grep -q 'ThreadCached' <<<"$report"; then
        fail "Zig report included the Rust allocator path"
    fi

    report=$(timeout 600 "$luajit" advisor/advise --lang "$lang" --bench "$bench" --rounds 3 --passes 1 \
        --validate "$scratch/oneway.tsa" "$scratch/ring.tsa") || fail "advise on worker transfers with $lang"
    grep -Eq '^  selection reuse upper bound .* 16256/16384 eligible requests, 16256/16384 cross-thread' <<<"$report" ||
        fail "$lang ring reuse"
    grep -Eq '^  held-out reuse upper bound .* 0/16384 eligible requests, 0/16384 cross-thread' <<<"$report" ||
        fail "$lang one-way reuse"
    grep -Eq '^Outcome: (abstain|stay-native|recommend (smp|c|native))$' <<<"$report" ||
        fail "$lang expected a decision excluding caches on one-way transfers"
done

if [ "$failures" -ne 0 ]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "all suites passed"
