#!/usr/bin/env bash
# Runs benchmark cells, each repetition against a fresh server. Every run goes to stderr, the
# medians with their range go to stdout. Method: docs/research/kv-benchmarks.md, "Runs", "Output"
# and "Deciding whether a build is faster".
#
# From the repository root:
#   src/benchmarks/run.sh [-n repetitions] [-w warm-up s] [-d measured s] [-s "old/kvz new/kvz"] [cell ...]
#
# A cell is workload:closed:connections:pipeline or workload:open:connections:rate, where rate is
# requests/s, or a % of the median b:closed:connections:1 of the first server in the same call.
# With -s, repetitions alternate between the servers, and two servers are compared.
# A server whose file name starts with "valkey" is driven over RESP: -s "zig-out/bin/kvz src/benchmarks/valkey.sh".
set -euo pipefail

# a server already running on this port must not get the connections
[[ ${KVZ_BENCH_NETNS:-} ]] ||
    KVZ_BENCH_NETNS=1 exec unshare -rn sh -c 'ip link set lo up && exec "$@"' sh "$0" "$@"

# "Runs": two separate performance cores of a Core Ultra 7 155U; see `lscpu -e` elsewhere
SERVER_CPU=0
CLIENT_CPU=2

reps=10 warmup=10 seconds=30 servers=()
while getopts n:w:d:s: opt; do
    case $opt in
        n) reps=$OPTARG ;;
        w) warmup=$OPTARG ;;
        d) seconds=$OPTARG ;;
        s) read -ra servers <<<"$OPTARG" ;;
        *) exit 2 ;;
    esac
done
shift $((OPTIND - 1))
cells=("$@")
((${#cells[@]})) || cells=(b:closed:1:{1,30} {a,b,c,usr}:closed:50:{1,30} b:open:50:{10,50,80}%)

zig build -Doptimize=ReleaseFast
((${#servers[@]})) || servers=(zig-out/bin/kvz)

commit=$(git rev-parse --short HEAD)$(git diff --quiet HEAD || echo -dirty)
governor=$(cat /sys/devices/system/cpu/cpu$SERVER_CPU/cpufreq/scaling_governor 2>/dev/null || echo unknown)
no_turbo=$(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || echo unknown)
load_average=$(cut -d' ' -f1 /proc/loadavg)

pid=
trap '[[ -z $pid ]] || kill "$pid"' EXIT

rows= failed=0
for cell in "${cells[@]}"; do
    IFS=: read -r workload mode conns load <<<"$cell"
    if [[ $mode == closed ]]; then
        args=(--pipeline "$load")
    elif [[ $load == *% ]]; then
        max=$(awk -F'\t' -v s="${servers[0]}" -v c="$conns" \
            '$1 == s && $3 == "b" && $4 == "closed" && $5 == c && $6 == 1 { print $8 }' <<<"$rows" |
            sort -n | awk '{ v[NR] = $1 } END { print int((v[int((NR + 1) / 2)] + v[int(NR / 2) + 1]) / 2) }')
        ((max > 0)) || { echo "$cell needs b:closed:$conns:1 before it" >&2; exit 2; }
        args=(--rate $((max * ${load%\%} / 100)))
    else
        args=(--rate "$load")
    fi
    for ((rep = 0; rep < reps; rep++)); do
        for server in "${servers[@]}"; do
            taskset -c $SERVER_CPU "$server" &
            pid=$!
            until (: </dev/tcp/127.0.0.1/25556) 2>/dev/null; do kill -0 "$pid"; sleep 0.05; done
            [[ ${server##*/} == valkey* ]] && resp=(--resp) || resp=()
            if out=$(taskset -c $CLIENT_CPU zig-out/bin/bench --workload "$workload" --conns "$conns" \
                --warmup "$warmup" --seconds "$seconds" --pid "$pid" "${args[@]}" "${resp[@]}"); then
                [[ -n $rows ]] || printf '%s\nserver\tcommit\t%s\tgovernor\tno_turbo\n' \
                    "$(grep '^#' <<<"$out")" "$(tail -n 2 <<<"$out" | head -n 1)" >&2
                row=$(printf '%s\t%s\t%s\t%s\t%s' "$server" "$commit" "$(tail -n 1 <<<"$out")" "$governor" "$no_turbo")
                echo "$row" >&2
                rows+=$row$'\n'
            else
                echo "FAILED: $cell on $server" >&2
                failed=1
            fi
            kill "$pid"
            wait "$pid" 2>/dev/null || true
            pid=
        done
    done
done

grep '^#' <<<"$out" || true
echo "# harness commit $commit, $reps x ($warmup s warm-up + $seconds s), governor $governor, no_turbo $no_turbo, load average $load_average at the start"
echo "# median (min-max) of the runs that succeeded; >= means its core was over 5% idle, so it can do at least this"
awk -F'\t' '
function sorted(key, col,    n, i, j, t) { # fills v[1..n]
    n = count[key]
    for (i = 1; i <= n; i++) {
        t = cellv[key, i, col] + 0
        for (j = i - 1; j > 0 && v[j] > t; j--) v[j + 1] = v[j]
        v[j + 1] = t
    }
    return n
}
function median(key, col,    n) { n = sorted(key, col); return (v[int((n + 1) / 2)] + v[int(n / 2) + 1]) / 2 }
NF {
    cell = $3 " | " $4 " | " $5 " | " $6 " | " $7
    key = cell SUBSEP $1
    if (!(cell in cells)) { cells[cell]; order[++ncells] = cell }
    if (!($1 in servers)) { servers[$1]; name[++nservers] = $1 }
    n = ++count[key]
    for (i = 8; i <= 17; i++) cellv[key, n, i] = $i
}
END {
    print "| server | workload | mode | conns | pipeline | target | runs | achieved/s | p50 us | p90 us | p99 us | p99.9 us | p99.99 us | max us | send_lag_p99 us | server_cpu | core_idle |"
    print "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"
    for (c = 1; c <= ncells; c++) for (s = 1; s <= nservers; s++) {
        key = order[c] SUBSEP name[s]
        if (!count[key]) continue
        printf "| %s | %s | %d |", name[s], order[c], count[key]
        for (i = 8; i <= 17; i++) {
            f = i == 8 ? "%.0f" : i >= 16 ? "%.2f" : "%.1f"
            atleast = i == 8 && order[c] ~ /closed/ && median(key, 17) > 0.05 ? ">= " : ""
            m = median(key, i)
            printf " %s" f " (" f "-" f ") |", atleast, m, v[1], v[count[key]]
        }
        print ""
    }
    if (nservers != 2) exit
    print "\n# second server against first: closed by achieved/s, open by p99"
    print "# a change is over 1% with a Mann-Whitney U of 23 or less; that bound is for 10 runs each"
    for (c = 1; c <= ncells; c++) {
        x = order[c] SUBSEP name[1]; y = order[c] SUBSEP name[2]
        if (!count[x] || !count[y]) continue
        i = order[c] ~ /closed/ ? 8 : 11
        u = 0
        for (a = 1; a <= count[x]; a++) for (b = 1; b <= count[y]; b++)
            u += cellv[x, a, i] + 0 < cellv[y, b, i] + 0 ? 1 : cellv[x, a, i] + 0 == cellv[y, b, i] + 0 ? 0.5 : 0
        if (count[x] * count[y] - u < u) u = count[x] * count[y] - u
        d = 100 * (median(y, i) / median(x, i) - 1)
        verdict = "no change shown"
        if (u <= 23 && (d > 1 || d < -1)) verdict = "changed"
        if (count[x] != 10 || count[y] != 10) verdict = "no verdict without 10 runs each"
        printf "%s: %+.1f%%, U = %g, %s\n", order[c], d, u, verdict
    }
}' <<<"$rows"
exit $failed
