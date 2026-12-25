# temperd-blood

Experimental Blood (`v0.0.20`) port of the core `temperd` durable single-owner actor engine, testing Blood's typed effects (`needs`/`provide`), pure-Blood SQLite (`vendor/bsqlite`), built-in `std.sim.Disk` power-loss sector-tear simulation, and `vendor/verify` exhaustive model checking.

## Toolchain

Blood `v0.0.20` is preinstalled at `/tmp/blood-eval/blood-0.0.20/blood`. Always set:

```sh
export PATH="/tmp/blood-eval/blood-0.0.20:$PATH"
```

Read `docs/blood/SKILL.md` (and `docs/blood/{effects,ownership,testing,concurrency}.md`) BEFORE writing Blood code so you use exact `v0.0.20` syntax.

Quick reference commands:
```sh
blood load .                    # once per worktree; initializes .blood/store
blood check pkg/<name>/         # fast incremental type + ownership + capability check
blood test pkg/<name>/          # run tests (VM for tape/pure, native for MemFs/SimDisk/bsqlite)
blood map --sig 'bsqlite.*'     # inspect exact vendored API signatures
blood show --docs bsqlite.Database
```

## Reference Specification (Read-Only)

The Rust `temperd` reference lives read-only at `/Users/openclaw/Development/temper-v2/vendor/temperd/`:
- `docs/ownership.md` + `crates/ownership/`
- `docs/storage.md` + `crates/storage/`
- `docs/execution.md` + `crates/execution/`
- `docs/timers.md` + `crates/timers/`
- `docs/simulation.md` + `crates/dst/` + `crates/testing/`

Do NOT edit anything inside `/Users/openclaw/Development/temper-v2/`.

## Architectural Invariants

1. **Zero `unsafe`:** Never use `std.Unsafe` or C FFI.
2. **Strict Sans-I/O cores (`caps: []`):**
   - `pkg/ownership`: pure Sans-I/O lease state machine over conditional-write `ObjectStore` operations. `caps: []` — no clock, no fs, no network.
   - `pkg/execution`: pure Sans-I/O actor execution (load-on-demand, 1 handler at a time, crash-safe reply gate, idle unload) + durable `Timers` core (wake entries, minute buckets, scanner election). `caps: []`.
   - `pkg/storage`: Sans-I/O `Storage` coordinator + LTX change-frame encoder/decoder + `ActorDb` on `bsqlite` (`needs { std.sys.Fs, std.sys.Clock }`) tested under `std.sim.Disk` power-loss cut sweeps (`512 B` sector tears).
   - `pkg/dst`: Multi-node deterministic cluster simulator (`provide { std.sys.Clock.Fixed, std.sys.MemFs, ... }`) + multi-cluster parallel storm fuzzer + throughput benchmark.
   - `pkg/node`: the server. Drives the real cores over a shared store directory, real SQLite files, the system clock and HTTP on 127.0.0.1. No protocol rule lives here.
3. **Never touch `vendor/verify` or `vendor/bsqlite`.**
4. **Stay strictly inside your assigned package directory** so worktree merges have zero conflicts.
5. **Prove it works:** Every package must pass `blood check pkg/<name>/` and `blood test pkg/<name>/` with real assertions and `verify` model/property checks before finishing.
