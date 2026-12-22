# Toy KV Store Server

A toy key-value store server written in **Zig nightly**, built as a learning project to teach myself SIMD and low-level performance optimization.

> **⚠️ Important caveat:** Network latency — the primary bottleneck for real-world databases — is not simulated in these benchmarks. This is a fun toy project, not a production system, and I've probably made many mistakes along the way.

## Protocol

One request per line, one reply line per request, in order. Keys are text, values are `u64`.

| Request | Reply |
|---|---|
| `GET key` | the value, or `-` if missing |
| `SET key value` | `+` |
| `DEL key` | `+` if removed, `-` if missing |
| anything invalid | `!` |

## Benchmark

```sh
src/benchmarks/run.sh > result.md 2> runs.tsv   # every cell: 13 x 10 runs, about 95 minutes
src/benchmarks/run.sh -n 3 b:closed:1:{1,30}    # while developing, about 5 minutes
```

Each run starts a fresh server on CPU 0 and the client on CPU 2, in a private network namespace, loads 1,000,000 records, warms up for 10 s and measures for 30 s. Every reply is checked, and a wrong one fails the run. The script prints the median and range of the repetitions; the options and the cell format are at the top of [run.sh](src/benchmarks/run.sh).

**The server handles one connection at a time**, so the default cells with 50 connections fail today. Until that changes, use `{a,b,c,usr}:closed:1:{1,30} b:open:1:{10,50,80}%` (about 80 minutes).

To compare two builds, build each into its own `--prefix` and alternate between them. Ten runs each are needed for a verdict. Compare a build with itself first to see the noise:

```sh
src/benchmarks/run.sh -s "old/bin/kvz new/bin/kvz" b:closed:1:{1,30}
```

### Workloads

| Name | GET / SET | Keys | From |
|---|---|---|---|
| `a`, `b`, `c` | 50/50, 95/5, 100/0 | YCSB's `user<hash>`, scrambled zipfian 0.99 | [YCSB](https://github.com/brianfrankcooper/YCSB) workloads A, B, C |
| `usr` | 99.8/0.2 | 21 bytes, same zipfian: **popularity skew assumed, not published** | Shaped like the USR pool in [Atikoglu et al. 2012](https://ranger.uta.edu/~sjiang/pubs/papers/atikoglu12-memcached.pdf) |

The research behind every parameter is in `docs/research/kv-benchmarks.md`.

- **Values are 3 digits (2 for `usr`)**, because a request line holds 31 bytes. YCSB's records are 1 KB.
- **You may say:** "YCSB workload B operation mix and request distribution (zipfian 0.99, 1,000,000 records), 3-digit integer values instead of 1 KB records, native Zig client, loopback, one server core", with the connections and pipeline depth.
- **You may not say:** "YCSB result", or compare with published YCSB or Redis numbers. `usr` does not reproduce Facebook's workload.
- `closed` cells give maximum throughput. Their latency is not the server's latency. For that, use `open` cells, which measure from when each request was due.
- **Use `core_idle` to see saturation.** `server_cpu` (user plus system time) leaves out the kernel's loopback work: a fully saturated test server read 0.80. `>=` marks closed cells whose core was over 5% idle, where the server was not the limit.
- Loopback says nothing about a real network. Close other programs first: anything else on CPUs 0-3 shows up in the tail.

### Profiling

While a benchmark runs, on a hybrid Intel CPU (elsewhere drop the `cpu_core/.../` wrapper):

```sh
perf stat -e cpu_core/cycles/,cpu_core/instructions/,cpu_core/cache-misses/ -p $(pgrep -x kvz) -- sleep 10
perf record -e cpu_core/cycles/ -g -p $(pgrep -x kvz) -- sleep 10 && perf report
strace -c -f -p $(pgrep -x kvz)
```

---

## V1 — Naive Implementation

Single-threaded with no event loop, no `io_uring`, inefficient branching, no SIMD, and inefficient tokenization.

```bash
zig build run
nc localhost 25556
```

---

## V2 — SIMD & Cache-Friendly Redesign

The core hashmap and parser are designed to be cache-friendly and use SIMD. Performance should improve further once Zig 0.16 lands `std.Io.Uring` socket support, which is currently not implemented.

### Disclaimers

- V2 **is not thread-safe** and probably isn't memory safe
- Only supports a small subset of actual Redis functionality (no persistence, etc.)
- The socket approach is likely much slower than Redis in real-world conditions
