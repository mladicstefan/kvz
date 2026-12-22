# kvz

kvz is an in-memory key-value store server written in Zig. One thread serves up to 1000 connections with `io_uring`. The hash table and the parser compare bytes with SIMD.

It needs the Zig nightly build, version 0.18.0-dev, and Linux 6.1 or newer with `io_uring` enabled.

```sh
zig build --release=fast
zig-out/bin/kvz
nc localhost 25556
```

The server listens on 127.0.0.1, port 25556.

To run the tests, use `zig build test`.

## Protocol

A client sends one request per line and gets one reply line per request, in order. Keys are text of up to 32 bytes. Values are `u64` numbers. A request line holds up to 63 bytes. Command names ignore case and keys do not.

| Request | Reply |
|---|---|
| `GET key` | the value, or `-` if the key is missing |
| `SET key value` | `+` |
| `DEL key` | `+` if the key was removed, `-` if it was missing |
| anything invalid | `!` |

## Limits

- The table has no locking, so the server uses one thread.
- The server writes nothing to disk.
- The server accepts connections from the same machine only.
- Redis clients do not work, because kvz has its own protocol.

## Benchmark results

Each figure is the median of 10 runs. A run loads 1,000,000 records, warms up for 10 seconds and measures for 30 seconds. The workloads are described under [Workloads](#workloads).

| Workload | Connections | Pipeline depth | Requests per second | Lowest run | Highest run |
|---|---|---|---|---|---|
| `b` | 1 | 1 | 62,582 | 56,755 | 62,895 |
| `b` | 1 | 30 | 1,077,678 | 977,644 | 1,220,308 |
| `a` | 50 | 1 | 166,958 | 158,675 | 168,330 |
| `a` | 50 | 30 | 2,299,481 | 2,266,872 | 2,309,125 |
| `b` | 50 | 1 | 168,088 | 167,127 | 168,368 |
| `b` | 50 | 30 | 2,187,794 | 1,984,841 | 2,351,722 |
| `c` | 50 | 1 | 161,106 | 123,500 | 166,700 |
| `c` | 50 | 30 | 1,871,776 | 1,803,511 | 2,090,955 |
| `usr` | 50 | 1 | 160,104 | 145,631 | 165,913 |
| `usr` | 50 | 30 | 1,899,152 | 1,812,045 | 2,014,200 |

The conditions of these runs:

- The commit was 24cd9ed.
- The machine was an Intel Core Ultra 7 155U running Linux 7.3.7.
- The server had one performance core and the client had another. They talked over loopback.
- The governor was `performance` and turbo was off, so the server core ran at 1.7 GHz.
- Other programs were running, among them a virtual machine.

With 50 connections the server core was busy 99% of the time or more, so those rows show what one core can serve. With one connection the server core was idle 29% to 39% of the time. The client was the limit there, and the server can serve at least the figure shown.

With turbo on, the same core runs at up to 4.8 GHz. Shorter runs with turbo on, at commit 24ec86b, reached about 377,000 requests per second at depth 1 and about 4,000,000 at depth 30, both with 50 connections.

### Latency

These runs send workload `b` at a fixed rate over 50 connections. They time each request from the moment it was due.

| Requests per second | Median | 99th percentile | Result |
|---|---|---|---|
| 16,830 | 18 µs | 1.6 ms | all 10 runs kept up |
| 84,100 | 28 µs | 2.2 ms | all 10 runs kept up |
| 134,470 | not measured | not measured | all 10 runs fell behind, at about 130,000 |

The slowest request in almost every run took 3.0 ms, whatever the load. Other programs were running on the two benchmark cores, so the 99th percentile here does not describe the server. A shorter run at commit 24ec86b, with turbo on and less else running, measured a 99th percentile of 35 µs at 37,700 requests per second.

## Comparison with Valkey

[Valkey](https://github.com/valkey-io/valkey) 9.2.2 ran on the same core as kvz, under the same client, workloads, connections and pipeline depths. The client spoke the Redis protocol to Valkey. The runs alternated between the two servers, 10 runs each.

| Workload | Connections | Pipeline depth | kvz requests per second | Valkey requests per second | kvz divided by Valkey |
|---|---|---|---|---|---|
| `b` | 1 | 1 | 62,076 | 49,214 | 1.26 |
| `b` | 50 | 1 | 158,583 | 123,316 | 1.29 |
| `b` | 50 | 30 | 1,900,304 | 847,984 | 2.24 |
| `a` | 50 | 30 | 2,077,056 | 740,760 | 2.80 |
| `c` | 50 | 30 | 1,661,596 | 735,395 | 2.26 |

In every row, each kvz run was faster than each Valkey run. The machine was busier than during the runs above, with compilers and a virtual machine running, so the ratios are more reliable than the absolute figures. The first row loads neither server fully.

At a fixed 61,658 requests per second, the median latency was 23 µs for kvz and 38 µs for Valkey. The 99th percentiles, 1.8 ms and 2.2 ms, showed no difference that the test could confirm.

After loading 1,000,000 records, kvz held 101 MB of memory and Valkey held 77 MB.

The comparison is unequal in these ways:

- Valkey is a general server with data types, expiry, eviction and replication. kvz has three commands, keys of up to 32 bytes and `u64` values.
- Each server speaks its own protocol. A `GET` is 28 bytes for kvz and 43 bytes for Valkey.
- Valkey was built from source with its defaults and started with `--save "" --appendonly no`. Its threaded I/O mode was not tested.

To repeat it, put `valkey-server` on `PATH` and run:

```sh
src/benchmarks/run.sh -s "zig-out/bin/kvz src/benchmarks/valkey.sh" b:closed:50:{1,30}
```

## Running the benchmark

```sh
src/benchmarks/run.sh > result.md 2> runs.tsv   # every cell: 13 x 10 runs, about 95 minutes
src/benchmarks/run.sh -n 3 b:closed:1:{1,30}    # while developing, about 5 minutes
```

Each run starts a fresh server on CPU 0 and the client on CPU 2, in a private network namespace. The client checks every reply, and a wrong reply fails the run. The script prints the median and the range of the repetitions. The options and the cell format are at the top of [run.sh](src/benchmarks/run.sh).

To compare two builds, build each into its own `--prefix` and let the script alternate between them. A verdict needs ten runs of each. Compare a build with itself first to see the noise.

```sh
src/benchmarks/run.sh -s "old/bin/kvz new/bin/kvz" b:closed:1:{1,30}
```

Close other programs first. Anything else on CPUs 0 to 3 shows up in the slowest requests.

### Workloads

| Name | GET and SET share | Keys | Source |
|---|---|---|---|
| `a`, `b`, `c` | 50/50, 95/5, 100/0 | YCSB's `user<hash>`, scrambled zipfian 0.99 | [YCSB](https://github.com/brianfrankcooper/YCSB) workloads A, B and C |
| `usr` | 99.8/0.2 | 21 bytes, same zipfian | The USR pool in [Atikoglu et al. 2012](https://ranger.uta.edu/~sjiang/pubs/papers/atikoglu12-memcached.pdf) |

The paper does not publish the popularity skew of the USR pool. The `usr` workload assumes the same zipfian as YCSB, so it does not reproduce Facebook's workload.

Values are 3 digits, and 2 digits for `usr`. YCSB's records are 1 KB.

### Describing a result

Describe a result like this, and add the connections and the pipeline depth:

> YCSB workload B operation mix and request distribution, zipfian 0.99 over 1,000,000 records, 3-digit integer values instead of 1 KB records, native Zig client, loopback, one server core.

Do not call it a YCSB result. Do not compare it with published YCSB or Redis numbers, which come from other hardware, clients and record sizes. Loopback says nothing about a real network.

### Reading the output

- `closed` cells give the highest throughput. Their latency is not the server's latency. For that, use `open` cells, which time each request from the moment it was due.
- `core_idle` shows whether the server was the limit. `>=` marks a closed cell whose server core was more than 5% idle.
- `server_cpu` is user time plus system time. It leaves out the kernel's loopback work, and a fully busy test server reads 0.80.

### Profiling

Run these while a benchmark runs. They are written for a hybrid Intel CPU. On other CPUs, use the plain event names such as `cycles`.

```sh
perf stat -e cpu_core/cycles/,cpu_core/instructions/,cpu_core/cache-misses/ -p $(pgrep -x kvz) -- sleep 10
perf record -e cpu_core/cycles/ -g -p $(pgrep -x kvz) -- sleep 10 && perf report
strace -c -f -p $(pgrep -x kvz)
```

## V2, the current server

- The hash table is a Swiss table. It compares the 16 control bytes of a group in one SIMD instruction. Each slot stores the key inline, up to 32 bytes, next to its value.
- The parser finds the spaces of a request line with one 64-byte SIMD compare.
- The server uses `std.os.linux.IoUring` directly, because `std.Io.Uring` has no TCP support yet.
- The server allocates every connection's buffers at startup and allocates nothing per request.

## V1, the naive implementation

V1 is in [src/v1/main.zig](src/v1/main.zig) and is no longer built. It used one thread with no event loop, no `io_uring` and no SIMD, and its branching and tokenizer were inefficient.

| Machine | Result | Throughput |
|---|---|---|
| Ryzen 7 3700X | 1,000,000 inserts in 39.97 s | about 25,019 inserts per second |
| Intel Core Ultra 7, hybrid cores | 1,000,000 inserts in 31.09 s | about 32,170 inserts per second |

These figures come from the project's first benchmark client, not from the benchmark above.
