# Require one usable measurement from perf stat -x, -e task-clock.
# A missing or unsupported counter must never reach the advisor's CPU input.
task_clock_ms() {
    awk -F, '
        $3 ~ /^task-clock(:.*)?$/ {
            count++
            if ($2 == "msec" && $1 ~ /^[0-9]+([.][0-9]+)?$/ && $1 + 0 > 0) value = $1
        }
        END {if (count != 1 || !value) exit 1; print value}
    ' "$1"
}

# Both pinned rustfmt inputs have formatting differences. Exit 1 alone
# can also mean an I/O error.
rustfmt_matches_diff() {
    [ "$1" = 1 ] && grep -q '^Diff in ' "$2" && cmp -s "$2" "$3"
}

rustfmt_valid_check() {
    [ -f "$3" ] && [ ! -s "$3" ] && rustfmt_matches_diff "$1" "$2" "$4"
}
