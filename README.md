# temperd-blood

Experimental Blood (`v0.0.20`) port of the `temperd` durable single-owner actor engine core.

## Packages

- `pkg/ownership` — Sans-I/O actor ownership leases over conditional-write object stores (`caps: []`), verified with `vendor/verify` exhaustive BFS model checking.
- `pkg/storage` — Per-actor SQLite (`vendor/bsqlite`), LTX change-file codec/replay, and `std.sim.Disk` 512 B sector-tear power-loss DST.
- `pkg/execution` — Sans-I/O actor execution (load-on-demand, single-handler serialization, crash-safe reply gate, idle unload) and durable timers (wake entries, minute buckets, scanner election).
- `pkg/dst` — Multi-node deterministic cluster simulator, multi-cluster parallel storm fuzzer (running multiple simulated clusters concurrently in one process without SQLite global VFS contention), and throughput benchmarks.
