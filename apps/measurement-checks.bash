benchmark_provenance() {
    local commit revision base candidate count state
    commit=$(git rev-parse HEAD) || return 1
    revision=unavailable
    base=unavailable
    if [ "$(git rev-parse --is-shallow-repository)" = false ] && git rev-parse --verify -q yolo >/dev/null; then
        # Count through the closest first-parent commit on yolo, even for a
        # detached checkout of a topic commit.
        while read -r candidate; do
            if git merge-base --is-ancestor "$candidate" "$commit"; then
                base=$candidate
                count=$(git rev-list --count "$base") || return 1
                revision="r$count-${commit:0:6}"
                break
            fi
        done < <(git rev-list --first-parent yolo)
    fi
    state=clean
    git diff --quiet HEAD || state=dirty
    echo "revision: $revision"
    echo "commit: $commit"
    echo "base: $base"
    echo "tracked files: $state"
}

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
