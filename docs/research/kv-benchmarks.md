# Benchmarking kvz: which workload, which harness

Researched 2026-12-22 against `master` at c03d1f4; line numbers refer to that commit. Two changes were in progress elsewhere and are listed under [Changes in progress](#changes-in-progress). Nothing was built into the repo and no benchmark was run. Statements marked **[inference]** are mine; everything else has a source next to it.

## Summary

- **Use YCSB's A, B and C mixes plus the shape of Facebook's USR pool.** YCSB is the recognised standard. USR is a published production workload with 16 or 21 byte keys and 2 byte values, and it fits kvz's wire format exactly.
- **Drive them from one native Zig client** that extends `src/benchmarks/benchmark.zig`. No existing standard tool speaks kvz's protocol.
- **`master` cannot be benchmarked honestly: the server never replies.** The `command-replies` branch (e3e2590) adds replies; merge it first (see [Prerequisites](#prerequisites)).
- **The current benchmark stores nothing.** It sends `val{d}`, which is not a `u64`, so every SET is dropped **[inference, from code]**. The `command-replies` branch still has this bug. The README's 489,721 ops/s and "3x faster than Redis" should not be used as a baseline.
- **The honest claim** is "YCSB workload A/B/C operation mix and request distribution, with 3-digit values, from a native client". It is not "a YCSB result".

## What kvz supports today

| Fact | Where |
|---|---|
| TCP on 127.0.0.1:25556 | `src/main.zig:53-55` |
| One text line per command, split on single spaces, ended by `\n` | `src/main.zig:40`, `src/Parser.zig:34-49` |
| Commands: GET, SET, DEL (any case). No scan, TTL, multi-get, increment or eviction | `src/Dispatcher.zig:60-89` |
| **No reply to any command.** The connection handler has no writer and GET discards the value | `src/main.zig:30-50`, `src/Dispatcher.zig:79-82` |
| Values are `u64` only. A value that does not parse is dropped silently | `src/Store.zig:6-7`, `src/Dispatcher.zig:84` |
| **A line is at most 31 bytes**, excluding `\n` | `src/Parser.zig:36`: `1 << @intCast(len)` on a `u32` |
| Keys are at most 32 bytes, stored inline | `src/SwissTable.zig:10,24` |
| One connection is served at a time; others wait in the backlog | `src/main.zig:64-73`: `io.async`, then an immediate `await` |
| Table starts at 2^10 slots and doubles at 7/8 full | `src/main.zig:58`, `src/SwissTable.zig:234-236` |
| `build.zig` has no benchmark step and does not install the server binary | `build.zig:7-20` |

The 31-byte limit was confirmed with a compile-time test of a copy of `Parser.zig`: 31 bytes pass, 32 bytes fail with "type 'u5' cannot represent integer value '32'". The other rows come from reading the code; the server was not run.

Two hazards for a benchmark, both **[inference, from code]**:

- **Deletes can hang the server.** `put` never reuses tombstones (`SwissTable.zig:224`), `del` lowers `size` (206), and resizing looks only at `size` (234). Insert/delete churn can use up every free slot, and then `lookup` (173-192) and `put` (223-241) loop forever.
- **The existing benchmark measures sending, not serving.** `src/benchmarks/benchmark.zig:19-24` stops the clock when the last write returns, while the server may still have a backlog.

### Changes in progress

Seen on 2026-12-22, not merged, may change:

- **Branch `command-replies`, commit e3e2590**, adds one reply line per request, in order: the value or `-` for GET, `+` for SET, `+` or `-` for DEL, `!` for anything invalid, including an empty line. The server flushes when its buffer holds no complete request, so pipelined replies go out together.
- **Its benchmark still sends `SET key{d} val{d}`.** By its own handler each of those now gets `!`. The client discards 2 bytes per reply without looking, and `!\n` is as long as `+\n`, so the failure stays hidden. It also still stops the clock when sending ends.
- **Uncommitted edits in the main working tree** reject lines of 32 bytes or more, more than 5 tokens, and missing arguments, instead of crashing. The 31-byte limit itself is unchanged.

### What the 31-byte line allows

| Key format | Longest GET | SET without value | Room for value |
|---|---|---|---|
| YCSB: `user` + up to 19 digits (23 B) | 27 B | 28 B | 3 digits (0-999) |
| Facebook USR: 21 B key | 25 B | 26 B | 5 digits; USR needs 2 |

YCSB's standard 1,000-byte record cannot be expressed.

## Candidates compared

| Benchmark | Defines | Drives kvz as is? | Fits kvz? |
|---|---|---|---|
| **YCSB A, B, C** | 50/50, 95/5, 100/0 read/update, zipfian 0.99 | No, needs a Java binding | Yes, except the 1 KB record |
| YCSB D | 95/5 read/insert, "latest" distribution | Same | Yes, adds a second generator |
| YCSB E | 95/5 **scan**/insert | Same | **No**, there is no scan |
| YCSB F | 50/50 read/read-modify-write | Same | As GET then SET in the client |
| go-ycsb | The same workloads in Go | No, needs a Go binding | Same as YCSB |
| **Facebook USR (2012)** | 99.8% GET, 16/21 B keys, 2 B values | No tool ships it | **Exactly** |
| Facebook ETC (2012), mutilate | about 30:1 GET:UPDATE, fitted size distributions | No, memcached only | No, keys and values too large |
| Twitter cache-trace (2020) | Real request logs from 54 clusters | No, needs a replayer | Partly: keys must be hashed, values replaced, TTL dropped |
| CacheBench | Real Facebook/Meta traces | No, runs inside CacheLib | No |
| db_bench | RocksDB workloads, trace replay | No, embedded RocksDB only | No |
| memtier_benchmark | Default 1:10 SET:GET, 32 B values | No: Redis or memcached protocol only | Its parameters could be copied |
| redis-/valkey-benchmark | One command at a time, 3 B values | No: Redis protocol only | Its parameters could be copied |

## 1. Recognised benchmarks and what they define

### YCSB

Repository: [brianfrankcooper/YCSB](https://github.com/brianfrankcooper/YCSB) at ae02b31.

| Workload | Mix | Distribution |
|---|---|---|
| A | read 0.5, update 0.5 | zipfian |
| B | read 0.95, update 0.05 | zipfian |
| C | read 1.0 | zipfian |
| D | read 0.95, insert 0.05 | latest |
| E | scan 0.95, insert 0.05, `maxscanlength=100`, uniform length | zipfian |
| F | read 0.5, readmodifywrite 0.5 | zipfian |

Source: `workloads/workloada` to `workloadf`. All six set `recordcount=1000` and `operationcount=1000`, which are placeholder sizes. `workloads/workload_template` uses larger ones: `recordcount=1000000` (line 38), `operationcount=3000000` (43), `fieldcount=10` (53), `fieldlength=100` (56), `insertorder=hashed` (107), `requestdistribution=zipfian` (111).

**Keys.** `"user"` + decimal of `Utils.hash(keynum)` when `insertorder=hashed` (`CoreWorkload.java:383-394`). The hash is 64-bit FNV-1a over the 8 bytes of the number, low byte first, then `Math.abs` (`Utils.java:43-65`).

**Zipfian generator** (`core/src/main/java/site/ycsb/generator/`):

- Constant 0.99 (`ZipfianGenerator.java:43`), using the method of Gray et al. (219-264).
- A, B and C use the *scrambled* form. It draws a rank from a fixed space of 10,000,000,000 items with a precomputed `ZETAN = 26.46902820178302`, then returns `fnvhash64(rank) % itemcount` (`ScrambledZipfianGenerator.java:33,35,89,101-106`). Hot keys are therefore spread over the key space.
- For A, B and C `itemcount` is `recordcount + 1`, and a draw past the last record is redrawn (`CoreWorkload.java:513-528, 719-731`).
- `latest` is `max - zipfian(max)` (`SkewedLatestGenerator.java:38-43`).

**Load model.** Each thread is a closed loop. `threadcount` defaults to 1 and `target` to 0, meaning unthrottled (`Client.java`). Latency is recorded per operation unless `measurement.interval` is set to `intended` or `both` (`Measurements.java:47`).

**Run length.** The [paper](https://courses.cs.duke.edu/fall13/compsci590.4/838-CloudPapers/ycsb.pdf) ran each experiment for 30 minutes (section 4.2), with 120 million 1 KB records over six servers (section 6.1). Its performance tier plots latency while offered throughput rises to saturation (section 3.1).

**Criticism.** [Cao et al., FAST'20](https://www.usenix.org/system/files/fast20-cao_zhichao.pdf) call YCSB the gold standard but show that it ignores key-space locality. Against replayed ZippyDB traffic it caused at least 500% more read bytes from storage (sections 7.1, 7.3). The cause is hot keys scattered across disk blocks, so for an in-memory hash table that already scatters keys it should matter little **[inference]**.

### memtier_benchmark, redis-benchmark, valkey-benchmark

| | memtier (609d7a1) | valkey-benchmark (2f51335) |
|---|---|---|
| Connections | 50 per thread x 4 threads | 50 |
| Requests | 10,000 per connection | 100,000 |
| Mix | SET:GET 1:10 | one command type per test |
| Value | 32 B | 3 B |
| Pipeline | 1 | 1 |
| Keys | random, `memtier-` prefix, max 10,000,000 | a single key unless `-r` is given |
| Protocols | Redis, RESP2/3, memcache text/binary/meta | RESP |
| Source | `memtier_benchmark.cpp:1640-1657, 2137-2149` | `src/valkey-benchmark.c:2416-2449, 2510` |

Neither can drive a custom protocol without writing a protocol class. Neither describes a real workload: these are tool defaults. redis-benchmark itself was not read; valkey-benchmark is its fork.

### Facebook, Atikoglu et al., SIGMETRICS 2012

[Paper](https://ranger.uta.edu/~sjiang/pubs/papers/atikoglu12-memcached.pdf). It describes five memcached pools. No trace was released.

**USR** (user account status) is the pool that fits kvz:

- GET is "over 99.8%" of operations (section 3.1).
- "it only has two key size values (16 B and 21 B) and virtually just one value size (2 B)" (section 3.2, figure 2).
- Hit rate 98.2% (table 2).
- Not published as numbers: the 16/21 B split and the popularity exponent.
- The authors warn that USR and SYS "may be interesting as edge cases, but probably not so much as models for synthetic workloads" (section 5). They call ETC the most representative pool.

**ETC** does not fit kvz's line, but these are its parameters for later (section 5, table 5):

- GET:UPDATE about 30:1; hit rate 81.4%; 50% of keys receive 1% of requests.
- Key size: generalised extreme value, mu 30.7984, sigma 8.20449, k 0.078688.
- Value size from 15 B up: generalised Pareto, theta 0, sigma 214.476, k 0.348238. Sizes 0-14 B come from a discrete table.
- Inter-arrival gap: generalised Pareto, sigma 16.0292, k 0.154971.

[mutilate](https://github.com/leverich/mutilate) (d65c6ef) has the ETC distributions built in as `fb_key`, `fb_value` and `fb_ia` (`Generator.cc:7-32`). It speaks memcached only.

### Twitter, Yang et al., OSDI 2020

[Paper](https://files.usenix.org/s3fs-public/cdn/osdi20-yang.pdf), [traces](https://github.com/twitter/cache-trace) (1c50367).

- 153 clusters collected, 54 analysed. More than 35% of clusters are write-heavy (over 30% writes). Popularity is zipfian with alpha mostly 1 to 2.5.
- About 85% of clusters have a mean key under 50 B. The median cluster's mean value is about 230 B.
- Format: CSV of `timestamp, anonymized key, key size, value size, client id, operation, TTL`.
- Size: **2.8 TB compressed, 14 TB raw**, split into zstd files of 1e9 lines. Licence CC-BY 4.0. Hosted by CMU PDL and SNIA. The CMU server reset my connection, so per-file sizes are unverified.
- Clusters with small items (`stat/2020Mar.md`): cluster 18 (18 B key, 37 B value, 96% get, alpha 2.10), cluster 44 (25/22, 98% get, alpha 1.41), cluster 2 (21/68, 100% get, alpha 1.49).

### CacheLib and RocksDB

- **CacheBench** creates a CacheLib cache inside its own process, so it cannot test a server. Its traces are public at `s3://cachelib-workload-sharing/pub/kvcache/202206/` (five CSVs of 4.68 to 4.89 GB) and newer folders. Source: `Cachebench_FB_HW_eval.md`, CacheLib 0add5ac.
- **db_bench** drives embedded RocksDB. Cao et al. measured mean key/value sizes of 27.1/126.7 B (UDB), 47.9/42.9 B (ZippyDB) and 10.45/46.8 B (UP2X) (table 2). They did not release the traces (section 9).

### What other fast stores publish

- **Garnet** (178f0aa): 8 B keys and values, uniform keys, 4,096 requests per batch for throughput, two separate VMs. Batching that deep hides per-request network cost **[inference]**.
- **FASTER** ([SIGMOD'18](https://www.microsoft.com/en-us/research/wp-content/uploads/2018/03/faster-sigmod18.pdf), section 7.1): "an extended version of the YCSB-A workload", 250 million 8 B keys, 8 B and 100 B values, uniform and zipfian 0.99, 30 s runs. Section 7.2.4 also ran redis-benchmark on localhost with `-d 8 -c 10` and pipeline depths from 1 to 200.
- **Redis's answer to Dragonfly** ([post](https://redis.io/blog/redis-architecture-13-years-later.md)) objects to comparing one single-threaded Redis process with a multi-threaded server. Its own runs use pipeline depths 1 and 30, 180 s, and a separate client machine. The lesson: always state core count and pipeline depth.
- KeyDB's published benchmarks were not researched.

## 2. Running them against a custom protocol

| Route | Cost | Verdict |
|---|---|---|
| Native client in Zig | One file, no dependency | **Recommended** |
| go-ycsb binding | A Go type with 8 methods (`pkg/ycsb/db.go:29-71`, f030f99), plus Go modules | Runner-up |
| YCSB binding | A Java class with read/insert/update/delete/scan, plus Maven (not installed) | More setup than go-ycsb |
| memtier or mutilate protocol class | C++ changes in a fork | No standard workload gained |
| Teach kvz the Redis protocol | Parser rewrite | Opens every Redis tool, but the owner has ruled out compatibility |

**Replaying a Twitter trace** needs: longer lines or keys hashed down to fit (losing the key-size distribution), value bytes replaced by a `u64`, `add`/`cas`/`incr` mapped to SET or dropped, and TTL dropped. More than 25% of clusters have a mean TTL under 20 minutes, so without TTL the table only grows and expiry misses disappear. What remains is the trace's key popularity and its mix.

## 3. What may honestly be claimed

YCSB asks people not to alter its core classes, because it is "a consistent standard that allows different users to compare results with the same workloads" (`CONTRIBUTING.md:105`). It asks the same for its generators: "we don't want to invalidate years of benchmarks" (107). I found no rule from the authors on naming re-implementations.

How published systems word it:

- **MICA** ([NSDI'14](https://www.usenix.org/system/files/conference/nsdi14/nsdi14-paper-lim.pdf), section 5.1) used 8 B keys and values from its own generator. It says its 50% and 95% GET mixes "correspond to YCSB's A and B workloads" and that skew 0.99 "is the same as YCSB's".
- **FASTER** says "an extended version of the YCSB-A workload" and lists its sizes.

**Say:** "YCSB workload B operation mix and request distribution (zipfian 0.99, 1,000,000 records), 3-digit integer values instead of 1 KB records, native Zig client, loopback, one server core."

**Do not say:** "YCSB result", "YCSB score", or any comparison with published YCSB or Redis numbers. A Redis comparison needs the same client logic, sizes, connections, pipeline depth and cores on both sides.

**Must match for that wording:** mix, scrambled zipfian with its constants, record count, key format, separate load and run phases. The record size is the one disclosed deviation.

For USR, say "shaped like the USR pool in Atikoglu et al. 2012". Popularity and key content are assumptions, because the paper does not give them.

## 4. Methodology

| Topic | Rule | Source |
|---|---|---|
| Open or closed loop | A closed loop caps outstanding requests, so it understates tail latency. Use it for maximum throughput only. In Treadmill's test at 80% load, closed-loop mutilate understated p99 by more than 2x | [Treadmill](https://www.jasonmars.org/wp-content/uploads/2020/04/ISCA.2016.47.pdf) II-A, III-C; [Schroeder et al.](https://www.usenix.org/legacy/event/nsdi06/tech/full_papers/schroeder/schroeder_html/) |
| Coordinated omission | Measure from when a request *should* have been sent. With one 1.4 s stall, the true p99 was 200x the uncorrected one | [wrk2 README](https://github.com/giltene/wrk2) |
| No target rate | Without a target there is no intended time, so "no correction will take place" | [Wakart](https://psy-lob-saw.blogspot.com/2015/03/fixing-ycsb-coordinated-omission.html) |
| Arrival process | Exponential gaps, as in Treadmill and mutilate's default | Treadmill III-A |
| Send timing | Spinning instead of sleeping cut harness error from about 146 us to about 3.1 us | Wakart |
| Histogram | Fixed-width buckets break under load. Use log-linear buckets with 3 significant digits | Treadmill II-B; [HdrHistogram](https://github.com/HdrHistogram/HdrHistogram) |
| Percentiles | Report up to p99.99 and the maximum; never average percentiles | wrk2 README; [write-up of Gil Tene's talk](https://bravenewgeek.com/everything-you-know-about-latency-is-wrong/) (secondary) |
| Warm-up and length | wrk2 calibrates for 10 s and says runs under 10-20 s may be useless. FASTER measures 30 s | wrk2 README; FASTER 7.1 |
| Repetitions | Restart the server for each run. Single runs converged to p99 values 15-67% away from the average, however long they ran | Treadmill II-D |
| Client overhead | A single client can rarely saturate a fast server without queueing in the client. Check that the server is the bottleneck | Treadmill II-C; YCSB `doc/tipsfaq.html` tip 1 |
| Request building | Building requests while sending lowers the load a client can offer, so build them first | wrk2 README |
| CPU noise | Performance governor, turbo off, sibling thread idle, pinned cores | [LLVM benchmarking tips](https://llvm.org/docs/Benchmarking.html) |
| TCP_NODELAY | Set it on both ends. memtier, mutilate, wrk2 and Valkey all do | `shard_connection.cpp:675`, `Connection.cc:264`, `wrk.c:313`, `anet.c:741` |

**Loopback on one machine.** There is no network card, so results say nothing about real network latency. Client and server also share the L3 cache, memory bandwidth and power budget. The numbers are good for comparing two builds of kvz on this machine, and weak as absolute claims **[inference]**.

## 5. Tooling on this machine

| Tool | Installed | Use |
|---|---|---|
| zig 0.18.0-dev.1936 | yes | Client and server |
| perf 7.3.10, flamegraph 0.6.11, samply 0.13.1 | yes | Profiling. `perf stat` as a normal user works |
| hyperfine 2.0.0 | yes | Wall time of whole commands, at least 10 runs by default. Too coarse here: it would time the load phase too |
| strace, numactl, taskset, gdb, python3 | yes | Syscall counts, pinning, debugging |
| go 1.27.5, java 21 | yes | Runner-up only. Maven is missing |
| poop | **no** | README says "Tested with Zig 0.15.1", so it probably does not build on 0.18 **[inference, not tried]** |
| memtier, redis-/valkey-benchmark, redis-server, wrk, wrk2, mutilate | **no** | Not needed |

**CPU:** Intel Core Ultra 7 155U, a hybrid laptop chip. Performance cores are CPUs 0-3, with thread pairs 0/1 and 2/3. CPUs 4-13 are slower cores. L3 is 12 MB. Governor is `powersave` and turbo is on. Unpinned runs can land on either core type, so pinning is required.

**Profiling.** Use the hybrid event name, or perf may count the wrong core type:

```sh
perf stat -e cpu_core/cycles/,cpu_core/instructions/,cpu_core/cache-misses/ -p $PID -- sleep 10
perf record -e cpu_core/cycles/ -g -p $PID -- sleep 10
```

Only `cycles:u` was tested here; it reported separate `cpu_core` and `cpu_atom` counters. Build with debug info when profiling.

## Recommendation

One native Zig client with a load phase, a closed-loop mode and a fixed-rate mode, plus one short shell script. Values marked † are my choice, not from a source.

### Prerequisites

1. **Merge replies.** The client below assumes the format in `command-replies`: one `\n`-terminated line per request, in order.
2. **TCP_NODELAY on accepted sockets.**
3. **Concurrent connections**, before any run with more than one. Until then a second connection waits until the first one closes.
4. **Fix tombstone handling** before adding any workload with DEL. The four below have none.

To compare the server before and after the io_uring port, do steps 1 and 2 on the current socket path first and measure that with one connection.

The old `SET key{d} val{d}` loop should be replaced, not kept as an extra mode.

### Workloads

| Name | GET | SET | Records | Key | Value |
|---|---|---|---|---|---|
| `a` | 50% | 50% | 1,000,000 | `user` + decimal `fnv(i)` | `100 + fnv(i) % 900` |
| `b` (headline) | 95% | 5% | same | same | same |
| `c` | 100% | 0 | same | same | same |
| `usr` | 99.8% | 0.2% | 1,000,000† | `u` + `fnv(i)` zero-padded to 20 digits† (21 B) | `10 + fnv(i) % 90` (2 B) |

- Mixes and record count: YCSB `workloada`-`c` and `workload_template`. USR mix and sizes: Atikoglu sections 3.1 and 3.2.
- **The value depends only on the key**†, so the client can check every GET. The cost is that a lost update goes unnoticed.
- `usr` uses the same zipfian generator†, because the paper gives no exponent. It uses only 21 B keys† and has no misses, where the real pool missed 1.8%.
- One million records need 2^21 slots at 49 bytes, about 103 MB, well above the 12 MB L3 **[inference]**.

### Key generator

```text
fnv(v):  h = 0xCBF29CE484222325
         repeat 8 times: h = (h ^ (v & 0xff)) *% 1099511628211; v >>= 8
         return abs(h as i64)

theta = 0.99   zetan = 26.46902820178302   items = 10_000_000_001
alpha = 1 / (1 - theta)
zeta2 = 1 + 0.5^theta
eta   = (1 - (2/items)^(1-theta)) / (1 - zeta2/zetan)

rank(u): uz = u * zetan
         if uz < 1          return 0
         if uz < 1+0.5^theta return 1
         return trunc(items * (eta*u - eta + 1)^alpha)

next():  loop { i = fnv(rank(uniform[0,1))) % (records + 1); if i < records return i }
```

Use `f64` and `std.Random` with a fixed seed†. Put these vectors in a `test` block. They come from a Python port of the YCSB source; the first three keys also match keys printed by [an independent YCSB user](https://datawine.github.io/ycsb-learning.html).

| Input | Expected |
|---|---|
| key 0 | `user6284781860667377211` |
| key 1 | `user8517097267634966620` |
| key 2 | `user1820151046732198393` |
| key 999999 | `user2744965632448235251` |
| `rank(0.03)`, `rank(0.05)`, `rank(0.25)`, `rank(0.5)` | 0, 1, 296, 134552 |
| rank 0 maps to record | 801320 |
| rank 1 maps to record | 216074 |
| 3,000,000 draws | record 801320 gets about 3.78%; the hottest 1% of records get about 40% |

### Client

One thread, one `epoll` loop that spins with timeout 0. `std.os.linux` has `epoll_*`, `sendto` and `recvfrom` in the installed Zig; use `MSG.DONTWAIT`.

1. **Prepare.** Build 3,000,000 operations (`workload_template`) before the clock starts. Store each request in a 32-byte slot with its length and record number. Repeat the list when it runs out.
2. **Load.** Insert all records on one connection, pipeline depth 30, and check every reply.
3. **Warm up** for 10 s and discard the samples.
4. **Measure** for 30 s.
5. **Fail** with a non-zero exit on a wrong value, a miss, an error reply or a closed connection.

Each connection keeps a queue of (start time, record number) for requests in flight. Replies are matched in order. Handle partial sends and split replies.

| Mode | Behaviour | Answers |
|---|---|---|
| `closed` | Keep `P` requests in flight per connection | Maximum throughput |
| `open` | Send at pre-planned times with exponential gaps, round-robin over connections, whether or not replies have arrived. Latency = reply time minus **planned** time | Latency at a given load |

In `open` mode, stop with "overloaded" if a connection has 4,096† requests in flight.

**Histogram:** 27,648 `u64` counters, for values up to 2^36 ns (68 s), error at most 1/1024. Checked in Python for the first 2^18 values:

```text
shift = max(0, bit_length(ns) - 11)
index = shift * 1024 + (ns >> shift)
```

### Runs

| Set | Mode | Workloads | Connections | Load |
|---|---|---|---|---|
| Before/after the port | closed | `b` | 1 | P = 1 and 30 |
| Throughput | closed | `a`, `b`, `c`, `usr` | 50 | P = 1 and 30 |
| Latency | open | `b` | 50 | 10%, 50%†, 80% of the `b` maximum at 50 connections, P = 1 |

- 50 connections is the valkey-benchmark default. Depths 1 and 30 are from Redis's post. 10% and 80% are Treadmill's load points.
- **When comparing builds, use the same absolute rates**, taken from the older build.
- **10 repetitions**, each with a fresh server. That is 13 cells x 10 x about 45 s, or about 100 minutes per build. While developing, run only `b` closed with 3 repetitions, about 5 minutes.
- Order the runs old, new, old, new, so heat and frequency drift hit both.

Server on CPU 0, client on CPU 2, CPUs 1 and 3 left idle:

```sh
taskset -c 0 ./kvz &
taskset -c 2 ./bench --workload b --mode closed --conns 50 --pipeline 30 --pid $!
```

Build both with `-Doptimize=ReleaseFast`. `build.zig` needs a `bench` executable and `b.installArtifact` for both binaries; build each version to its own `--prefix`. `/tmp` is mounted noexec on this machine.

For quiet runs, on mains power, the owner can set these as root. They last until reboot:

```sh
echo performance | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor
echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo
```

### Output

One tab-separated line per run: commit, workload, mode, connections, pipeline, target rate, achieved rate, p50, p90, p99, p99.9, p99.99, max, `send_lag_p99`, `server_cpu`, governor, `no_turbo`.

- **`server_cpu`**: CPU time from `/proc/<pid>/stat` over the measured window, divided by wall time. If a closed run shows under 0.95†, the client was the limit. Report the result as "at least".
- **`send_lag_p99`**: actual minus planned send time. If it is close to the reported latency, the client is what is being measured.
- An open run counts only if the achieved rate is at least 99%† of the target.
- Closed-loop latency is printed but must be labelled "closed loop". Do not quote it as the server's latency.

### Deciding whether a build is faster

First compare a build with itself, to learn the noise. Then, for each cell, report the median and range of 10 runs per build. Call it a change only if both hold:

1. The Mann-Whitney U statistic is 23 or less. For 10 against 10 that is p < 0.05 two-sided (computed exactly: 0.043).
2. The medians differ by more than 1%, the threshold poop uses (`src/main.zig:549-560`, e1a802d).

With 13 cells, expect about one false alarm in two full comparisons **[inference]**. Re-run a surprising cell before believing it.

### Left out, and why

| Left out | Why | Add when |
|---|---|---|
| YCSB E | kvz has no scan | Scan exists |
| YCSB D and F | D needs another generator; F is close to A | Inserts or read-modify-write matter |
| DEL, TTL, eviction | Tombstone hazard; no TTL | Those features are fixed or added |
| ETC and trace replay | Sizes do not fit | Lines hold about 300 B or more† and values are bytes |
| No-op calibration server | `server_cpu` and `send_lag_p99` cover the same risk | Those two look suspicious |
| Multi-threaded client | One thread may saturate a one-core server | `server_cpu` stays under 0.95 |
| CI job | Shared runners are too noisy | A dedicated machine exists |

### Runner-up: a go-ycsb binding

Write a kvz `DB` type for [go-ycsb](https://github.com/pingcap/go-ycsb), which describes itself as "a Go port of YCSB" that supports all its generators and the core workload.

- **Gain:** an outside, recognised generator and tool. You may then say "run with go-ycsb".
- **Cost:** Go module dependencies, a client likely to saturate before kvz does **[inference]**, and field data squeezed into a `u64`, so the record size still deviates.
- **Best use:** a one-time cross-check of the native client's mix and hit pattern.

Twitter replay is the better *real* workload in the long run. It ranks lower because it needs larger lines, byte values and a multi-gigabyte download first.

## Sources

PDF text was read through the r.jina.ai text renderer, so figures were not seen as images. Repositories were read at the commits given.

### Read in full

- Atikoglu et al. 2012; MICA (NSDI'14); YCSB paper
- Wakart on coordinated omission; Redis "13 years later"; LLVM benchmarking tips; HdrHistogram README; Brave New Geek on Tene's talk (secondary source)
- YCSB workload files, the generators cited, `Utils.java`
- READMEs of wrk2, mutilate, poop, go-ycsb and cache-trace; cache-trace `stat/2020Mar.md`

### Read in part

- Treadmill (first 40,000 of 72,087 characters: sections I-III and part of IV)
- FASTER (characters 40,000-80,000: section 6.2 to the references)
- Yang et al. (first 40,000 of 91,300: to section 4.6.1)
- Cao et al. (0-40,000 and 47,000 to the end; the gap is in section 6)
- Schroeder et al. (first 40,000 of 68,835)
- YCSB `CoreWorkload.java`, `ClientThread.java`, `Client.java`, `Measurements.java`; memtier, valkey-benchmark, mutilate, poop, Garnet and CacheLib: the cited parts

### Seen only as snippet / not verified

- Independent YCSB key listing (datawine.github.io): search snippet only
- Gil Tene's talk: no transcript found, so it is cited only through his wrk2 README and the secondary write-up
- CMU download server: connection reset
- redis-benchmark source, KeyDB benchmarks, Mytkowicz et al. on measurement bias: not read

Five rows of a Twitter sample file were seen when a shallow clone checked samples out. The clone was then deleted. No full trace was downloaded.

## Open questions

1. **Is the `command-replies` format final?** The client depends on it only for parsing replies.
2. **Will the 31-byte line limit be raised?** If so, use a full `u64` value for YCSB, and rerun the baseline.
3. **May the governor and turbo be changed for runs?** That needs root. Without it, expect more spread.
4. **Is one client thread enough?** Only a run will tell; read `server_cpu`.
5. **Should the README's "3x faster than Redis" be withdrawn?** No evidence found here supports it.
