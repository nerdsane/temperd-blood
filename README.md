# temperd-blood

An experimental port of `temperd`'s core to Blood `v0.0.20`: actors that keep their state in SQLite, run on one node at a time, and lose nothing they have acknowledged when a node dies. It has no `unsafe` of its own and no C SQLite. It is a language trial, not a server: there is no network listener and no S3 client.

## How it works

Each actor is one small SQLite database. A node takes a lease on the actor in the object store, restores the database from there, runs one handler at a time, and uploads a change file after every commit. A reply leaves only when the change file is stored **and** the node has just checked that it still holds the lease. If the node dies, another waits out the lease and restores from the change files.

| Package | What it does |
| --- | --- |
| `pkg/ownership` | Who owns which actor: one lease record per actor, conditional writes, an epoch that only rises. |
| `pkg/storage` | The actor's database on `bsqlite`, the change files, and the restore plan. |
| `pkg/execution` | When actors load, run, answer and unload, and durable timers that wake an unloaded actor. |
| `pkg/dst` | A whole cluster in one thread, a ledger to run on it, an audit, and a storm of many clusters at once. |

Ownership, storage's coordinator, execution and timers are state machines: events go in, effects come out, and they never touch a clock, a file or a socket. `pkg/dst` carries out the effects, so the simulator runs the real cores and real SQLite files.

## The simulated cluster

Three nodes serve four accounts over one shared object store. One seed decides everything:

- **Requests and answers** take a random time, arrive out of order, or are lost. A lost answer may belong to a write that landed, and a slow write can land after its sender has died or been replaced.
- **Nodes** crash, pause for up to 3.5 s with a 2 s lease, and come back as a new process, half the time with an empty disk. Their clocks differ by up to the 150 ms the lease allows for.
- **Commits and timer firings** fail now and then, and ownership checks sometimes get no answer.
- **The client** makes deposits, withdrawals, balance reads and scheduled credits, and asks again until it hears back.

The audit does not take a node's word for anything. When a change file lands, it reads the store as the next owner would. These rules hold throughout, and the first one broken ends the run with its seed and step:

- No two processes hold authority over one account, and `ownership.validate` finds nothing wrong.
- Everything a client was told is in what a restore would find, at the moment the reply leaves and ever after.
- The books add up: the balance is deposits and credits less withdrawals, never overdrawn, and each scheduled credit is either waiting with its timer or paid once.
- After the faults stop, every request is answered, every scheduled credit is paid, no wake entry is left, and every account unloads.
- Each account restored into a fresh SQLite file matches the change files row for row.

A trace hash (FNV-1a, 64 bits) covers every event, every commit, the effects of the ownership, execution and timer cores, and the final SQLite rows.

## Tests and proofs

151 tests pass:

| Package | Tests | Beyond ordinary tests |
| --- | --- | --- |
| `ownership` | 35 | A model checker tries every order of events in a small cluster. |
| `storage` | 40 | The same for the coordinator. Power is cut at every write and sync of a commit and of a restore, with torn 512-byte sectors. |
| `execution` | 68 | The same for the actor core and for the timer core. |
| `dst` | 8 | Seeds 0 to 15 give the same trace run in turn and at once, with no broken rule. |

The model checks are complete only for the small clusters they describe. They and the storm are also run with bugs planted on purpose, which they must catch. For the storm, out of 10,000 seeds of 1,000 steps each:

| Planted bug | Seeds that caught it |
| --- | --- |
| Reply before the change is stored | 10,000 |
| Pay a credit without clearing its timer | 10,000 |
| A clock 4 s off, where 150 ms is allowed | 9,466 |
| Never check whether the lease still runs | 3 |
| None | 0 broken rules in 14,077,465 steps, 22,024 crashes and 32,496 failovers |

The last bug shows how much the number of seeds matters: 16 would have missed it. The test pins a seed that catches it.

## Speed

Rust `temperd-dst` can run only one cluster at a time in a process, because C SQLite's file system layer and random generator are global to the process. `bsqlite` keeps no such state, so each cluster here gets its own in-memory file system and runs on any thread.

Measured on 25 December 2026 on a Mac Mini (Apple M4, 4 fast and 6 efficient cores) with other work running (load average about 13). Each figure is the median of 5 rounds, and both ways gave the same trace for every seed.

| Storm | In turn, 1 thread | At once, 10 threads | Speedup |
| --- | --- | --- | --- |
| 64 clusters, 600 steps | 307.2 ms: 208 seeds/s, 209,200 steps/s | 68.0 ms: 939 seeds/s, 943,940 steps/s | 4.51x |
| 1,000 clusters, 1,000 steps | 6,685 ms: 149 seeds/s, 211,549 steps/s | 1,296 ms: 771 seeds/s, 1,091,237 steps/s | 5.15x |

The larger storm made 66,858 SQLite commits, went through 2,280 crashes and 3,315 failovers, and paid 12,939 scheduled credits, with no broken rule. Its trace is `d718f9e40f9476d4`, and the smaller one's is `d731c286a07fe598`.

It scales with the fast cores and gains little after them. With 256 clusters:

| Threads | 1 | 2 | 4 | 8 | 10 |
| --- | --- | --- | --- | --- | --- |
| Speedup | 1.04x | 1.98x | 3.90x | 5.19x | 5.08x |

A step is one event, such as a message arriving or a clock tick, so most steps do not touch SQLite. These numbers say how fast the simulator searches. They are not the throughput of a server, and Rust `temperd-dst` was not timed for comparison.

## Run it

```sh
export PATH="/tmp/blood-eval/blood-0.0.20:$PATH"
blood load .                                   # once per checkout
blood test pkg/ownership/ pkg/storage/ pkg/execution/ pkg/dst/
blood build dst.main --release -o /tmp/temperd-blood-storm
/tmp/temperd-blood-storm                       # 64 seeds, 600 steps
/tmp/temperd-blood-storm 1000 1000             # SEEDS STEPS
/tmp/temperd-blood-storm 1 1000 5778           # one seed again: SEEDS STEPS FIRST_SEED
```

It exits 1 if a rule broke or the two ways differ. `BLOOD_THREADS` sets the number of threads.

## What driving the cores taught

Four things a driver has to get right that no single core's tests show:

- **Hold replies until the new owner's first snapshot is stored.** After a takeover, storage says `Restored` before that, and execution counts the restored state as durable. Until the snapshot lands, a late one from an owner in between can hide the newest restored change. 100,000 storm seeds with this guard off never hit it, so a written test shows the order of events.
- **Ask `may_release` after every storage step.** A snapshot of already durable state is stored without a `Durable` event. A driver that waited for one left accounts loaded for good in 16 of 2,000 seeds.
- **Ask `authority` at the moment it matters.** An earlier `Acquired`, or not having heard `Fenced`, proves nothing after a pause.
- **An unload can lose its lease on the way out.** The state is already stored by then, so the driver has to finish the unload when `Fenced` comes instead of `Released`.

## Not covered

- Crashes in the cluster close SQLite files cleanly. Torn writes are tested in `pkg/storage`, on one database at a time.
- Object listings are complete and stored bytes are never damaged.
- Actors do not send messages to one another.
