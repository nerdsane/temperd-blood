# temperd-blood

An experimental port of `temperd`'s core to Blood `v0.0.20`: actors that keep their state in SQLite, run on one node at a time, and lose nothing they have acknowledged when a node dies. It has no `unsafe` of its own and no C SQLite. It runs as a real server: nodes on one machine share a store directory, speak HTTP and JSON, and take over from each other after `kill -9`. It is still a language trial, with no S3 client and no way to say who may call it.

## Quickstart

Build it. The first line is where this machine keeps the compiler.

```sh
export PATH="/tmp/blood-eval/blood-0.0.20:$PATH"
blood load .                                   # once per checkout
blood build pkg/node --release -o /tmp/temperd-blood
```

Kill a node and watch another process take over its actor, its balance and its pending timer:

```sh
bash scripts/demo_failover.sh
```

Run a node of your own and use it:

```sh
/tmp/temperd-blood serve --node n1 --port 17001 --store /tmp/temperd/store --data /tmp/temperd/n1

curl -d '{"amount":100,"req_id":"r1"}' http://127.0.0.1:17001/actors/acct-1/deposit
curl -d '{"amount":25,"delay_ms":1500,"req_id":"r2"}' http://127.0.0.1:17001/actors/acct-1/schedule
curl http://127.0.0.1:17001/actors/acct-1
```

For more nodes, give each its own `--node`, `--port` and `--data`, and all of them the same `--store` and `--lease-ms`.

Search for broken rules in simulated clusters, by default 64 seeds of 600 steps:

```sh
/tmp/temperd-blood storm [seeds] [steps] [first_seed]
```

### Requests

| Request | Body | What it does |
| --- | --- | --- |
| `GET /health` | | The node, its boot number, whether it scans for due timers, and how many actors it holds. |
| `GET /actors/<id>` | | The balance, the key-value rows, the pending timers, the epoch and the last transaction. |
| `GET /actors/<id>/kv/<key>` | | One value, or `404`. |
| `POST /actors/<id>/deposit` | `{"amount":100,"req_id":"r1"}` | Adds to the balance. |
| `POST /actors/<id>/withdraw` | `{"amount":40,"req_id":"r2"}` | Takes from it, or `400` if there is too little. |
| `POST /actors/<id>/schedule` | `{"amount":25,"delay_ms":1500,"req_id":"r3"}` | Adds to it later, from a timer that survives a crash. |
| `POST /actors/<id>/kv` | `{"key":"status","value":"live","req_id":"r4"}` | Stores a value. |
| `POST /actors/<id>/kv_del` | `{"key":"status","req_id":"r5"}` | Removes one. |
| `POST /actors/<id>/unload` | | Stores the actor and gives up its lease, so any node may take it at once. |

- **`200`** means the change is stored and survives a crash of this node.
- **`400`** means the request is wrong or cannot be done. A refused `req_id` can be used again.
- **`503`** with `"retryable":true` means another node holds the actor, or nobody can say what happened. Send the same request again, here or to another node. A `req_id` takes effect once, and a repeat is answered with `"duplicate":true`.

### What to know before relying on it

- **It listens on 127.0.0.1 and lets anyone in.** There are no accounts and no TLS.
- **The store is a directory on a local disk.** It relies on `flock` and `rename`, which a network file system may not honour.
- **Nodes do not forward requests.** The `503` names the node that holds the actor.
- **Stopping a node is the same as killing it.** Nothing is lost, and its actors move once their leases end.
- **Every write waits for the disk several times**, and a node does one thing at a time. On a Mac Mini one client's write took 37 ms (the median of 100), and three nodes with 24 clients on the same disk stored about 28 changes a second.
- **A node holds a limited number of actors at once:** 33 with the default lease. Each renews its own lease with a write to disk. When all places are taken, the actor asked least recently makes room.

## How it works

Each actor is one small SQLite database. A node takes a lease on the actor in the object store, restores the database from there, runs one handler at a time, and uploads a change file after every commit. A reply leaves only when everything its handler saw is stored under this owner's own epoch **and** the node has just checked that it still holds the lease. If the node dies, another waits out the lease and restores from the change files.

| Package | What it does |
| --- | --- |
| `pkg/ownership` | Who owns which actor: one lease record per actor, conditional writes, an epoch that only rises. |
| `pkg/storage` | The actor's database on `bsqlite`, the change files, and the restore plan. |
| `pkg/execution` | When actors load, run, answer and unload, and durable timers that wake an unloaded actor. |
| `pkg/dst` | A whole cluster in one thread, a ledger to run on it, an audit, and a storm of many clusters at once. |
| `pkg/node` | The server: an object store in a directory, the ledger and key-value actor, the loop that drives the cores, and HTTP. |

Ownership, storage's coordinator, execution and timers are state machines: events go in, effects come out, and they never touch a clock, a file or a socket. `pkg/dst` carries out the effects in a simulation and `pkg/node` on a real clock, disk and network, so both run the same cores and real SQLite files. `pkg/node` holds no copy of a protocol rule.

## The simulated cluster

Three nodes serve four accounts over one shared object store. One seed decides everything:

- **Requests and answers** take a random time, arrive out of order, or are lost. A lost answer may belong to a write that landed, and a slow write can land after its sender has died or been replaced.
- **Nodes** crash, pause for up to 3.5 s with a 2 s lease, and come back as a new process, half the time with an empty disk. Their clocks differ by up to the 150 ms the lease allows for.
- **Commits and timer firings** fail now and then, and ownership checks sometimes get no answer.
- **The client** makes deposits, withdrawals, balance reads, scheduled credits and transfers, and asks again until it hears back.
- **Accounts** message each other for a transfer. The sender keeps a timer that asks again until the other account confirms, and the receiver takes each transfer once.

The audit does not take a node's word for anything. When a change file lands, it reads the store as the next owner would. These rules hold throughout, and the first one broken ends the run with its seed and step:

- No two processes hold authority over one account, and `ownership.validate` finds nothing wrong.
- Everything a client was told, errors included, is in what a restore would find, at the moment the reply leaves and ever after.
- No message is called refused after its handler began.
- A saved timer always has a wake entry in time for it.
- The books add up: no balance is overdrawn, each scheduled credit is either waiting with its timer or paid once, and each transfer leaves one account and reaches the other once.
- After the faults stop, every request is answered, every scheduled credit is paid, no wake entry is left, and every account unloads.
- Each account restored into a fresh SQLite file matches the change files row for row.

A trace hash (FNV-1a, 64 bits) covers every event, every commit, the effects of the ownership, execution and timer cores, and the final SQLite rows.

## Tests and proofs

211 tests pass:

| Package | Tests | Beyond ordinary tests |
| --- | --- | --- |
| `ownership` | 35 | A model checker tries every order of events in a small cluster. |
| `storage` | 40 | The same for the coordinator. Power is cut at every write and sync of a commit and of a restore, with torn 512-byte sectors. |
| `execution` | 76 | The same for the actor core and for the timer core. |
| `dst` | 38 | Seeds 0 to 15 give the same trace run in turn and at once, with no broken rule. 30 tests replay named races, below. |
| `node` | 22 | Whole nodes over one store on a clock the test moves, eight threads that race for one key, and a server on a real socket. |

`scripts/demo_failover.sh` checks the same with two real processes and `kill -9`.

The model checks are complete only for the small clusters they describe. They and the storm are also run with bugs planted on purpose, which they must catch. For the storm, out of 10,000 seeds of 1,000 steps each:

| Planted bug | Seeds that caught it |
| --- | --- |
| Reply before the change is stored | 10,000 |
| Pay a credit without clearing its timer | 10,000 |
| A clock 4 s off, where 150 ms is allowed | 9,481 |
| Never check whether the lease still runs | 2 |
| None | 0 broken rules in 14,356,656 steps, 21,477 crashes, 32,216 failovers and 44,222 transfers |

The last bug shows how much the number of seeds matters: 16 would have missed it. The test pins a seed that catches it.

## Quint race catalog

`temperd` keeps named race scripts in its Quint models. All 25 from the audited files are replayed here against the real Blood cores, most in `pkg/dst/race_catalog_tests.blood`. Each replay has a fixed opening and then takes its racing steps in every order, up to 120 of them. On the cluster, every step must have had something to do in at least one order, and the audit above decides.

**Blocked** means the code already withstood it. **Found & Fixed** means the audit or this wave found a real gap in the cores.

| Race | Verdict | What stops it |
| --- | --- | --- |
| **`execution_races.qnt`** | | |
| Fence during an await | Blocked | A message whose handler began ends as `Unknown`, never as refused. |
| Ticket added during a check | Blocked | A lease check frees only the replies that were stored when it began. |
| Message during closing | Blocked | It waits for the unload, then loads the actor again. |
| Reload beside leftover work | Blocked | No load starts until the old handler has ended. |
| Error behind an upload | Blocked | Errors go through the reply gate too. |
| Lost claim during a load | Blocked | Every waiting message is refused once. |
| Failed handler beside a capture | Blocked | A change file is made by the commit itself, so there is no separate capture to race with. The replay fails the commit. |
| Commits against the log limit | **Found & Fixed** | Nothing limited the finished runs waiting for a slow store. `held_limit` now does. Blood has no WAL capture, so this limit takes the place of the log's. |
| **`actor_requests_races.qnt`** | | |
| Request and crash | Blocked | A request leaves only when the change that made it is stored. |
| Reply and crash | Blocked | So does a reply. |
| Cancel and crash | Blocked | The timer is a row in the same transaction. |
| Two unsaved handlers | Blocked | Files are uploaded one at a time, in order. |
| Repeat behind an unsaved credit | Blocked | Replies leave in order, so the repeat's waits for the first. |
| Two Responses in either order | Blocked | Each cancels only its own timer. |
| **`timer_entries_races.qnt`** | | |
| Entry and file | Blocked | The commit waits until the wake entry is stored. |
| Replaced owner's late file and the delete | Blocked | An entry is deleted only past the reply gate. |
| Rollback, its delete and the next entry | Blocked | Entry names never repeat. |
| Wake from an old entry and a new change | Blocked | A run decides from the database, and the delete waits for the gate. |
| Wake from the entry an open change has stored | Blocked | The same. |
| **`timer_firing_races.qnt`** | | |
| Failure and next firing | **Found & Fixed** | A firing whose commit or wake entry failed lost its retry, and so did a retry run whose commit failed. The timer then fired again with no retry spent and no wait. |
| **`storage_handover.qnt`** | | |
| Replaced owner | Blocked | A restore never mixes epochs. |
| Listing gap | Blocked | A restore stops at the first missing file. |
| Dead claimant | **Found & Fixed** | Execution counted restored state as stored. A dead claimant's late snapshot could then hide something a client had been told. A load now asks for its state to be stored again, and replies wait for that. |
| Claim after its sender died | Blocked | Claims are conditional writes. |
| Local reuse | Out of scope | Blood never reuses a local database, it always restores. The replay shows that a stale local file is discarded. |

That is 21 blocked, 3 found and fixed, and 1 out of scope.

`ownership.qnt` has no race scripts, so these come from its actions, its comments and its one planted bug:

| Hazard | Verdict | Where it is tested |
| --- | --- | --- |
| Two nodes claim from one record, and the winner's answer is lost | Blocked | `race_catalog_tests` |
| A renewal lands between a claim's read and its write | Blocked | `race_catalog_tests` |
| News of a claim that has been superseded | Blocked | `race_catalog_tests`, `ownership_tests` |
| A lost claim answer is settled by a read | Blocked | `ownership_tests` |
| A paused owner is asked before it hears that its lease ended | Blocked | `race_catalog_tests` |
| An upload lands after its sender died | Blocked | The dead claimant replay |
| A check reused for a later reply (`unsafeReuse`) | Blocked | The "ticket added during a check" replay |
| A handoff while the next owner asks | Blocked | `race_catalog_tests` |
| An idle actor unloads and its node keeps the record (`evict`, `giveUp`) | Out of scope | Blood gives the lease back on every unload. |

To check that the replays can fail, 31 rules were taken out of a copy one at a time. The replays caught 26, and each replay failed for at least one. The packages' own tests caught 4 more, one of them only after a test was extended. Nothing caught the last: a driver that gives a lease back without asking `may_release`. That check is a second safeguard, because an actor counts as idle only when every change it answered for is stored.

Not audited: `messaging_races.qnt` and the two `actor_deploy` race files. The replays cover the orders in each script, not every order the models allow.

## Speed

Rust `temperd-dst` can run only one cluster at a time in a process, because C SQLite's file system layer and random generator are global to the process. `bsqlite` keeps no such state, so each cluster here gets its own in-memory file system and runs on any thread.

Measured on 25 December 2026 on a Mac Mini (Apple M4, 4 fast and 6 efficient cores) with a lot of other work running (load average about 29). Each figure is the median of 5 rounds, and both ways gave the same trace for every seed.

| Storm | In turn, 1 thread | At once, 10 threads | Speedup |
| --- | --- | --- | --- |
| 64 clusters, 600 steps | 344.6 ms: 185 seeds/s, 191,527 steps/s | 65.4 ms: 978 seeds/s, 1,009,318 steps/s | 5.26x |
| 1,000 clusters, 1,000 steps | 7,528.5 ms: 132 seeds/s, 192,069 steps/s | 1,328.4 ms: 752 seeds/s, 1,088,513 steps/s | 5.66x |

The larger storm made 76,996 SQLite commits, went through 2,190 crashes and 3,297 failovers, fired 12,551 timers and made 4,331 transfers, with no broken rule. Its trace is `e7205b4b706d9e3b`, and the smaller one's is `23792589b9b32a60`.

It scales with the fast cores and gains less after them. With 256 clusters of 1,000 steps:

| Threads | 1 | 2 | 4 | 8 | 10 |
| --- | --- | --- | --- | --- | --- |
| Speedup | 0.99x | 1.94x | 3.93x | 5.26x | 6.13x |

A step is one event, such as a message arriving or a clock tick, so most steps do not touch SQLite. These numbers say how fast the simulator searches. They are not the throughput of a server, and Rust `temperd-dst` was not timed for comparison.

## Run the tests and the storm

```sh
export PATH="/tmp/blood-eval/blood-0.0.20:$PATH"
blood load .                                   # once per checkout
blood test pkg/ownership pkg/storage pkg/execution pkg/dst pkg/node
blood build pkg/node --release -o /tmp/temperd-blood
/tmp/temperd-blood storm                       # 64 seeds, 600 steps
/tmp/temperd-blood storm 1000 1000             # SEEDS STEPS
/tmp/temperd-blood storm 1 1000 9940           # one seed again: SEEDS STEPS FIRST_SEED
```

The storm exits 1 if a rule broke or the two ways differ. `BLOOD_THREADS` sets the number of threads.

## What driving the cores taught

Four things that no single core's tests showed:

- **Restored state is not stored state.** Until the new owner's own snapshot lands, a late one from an owner in between can hide the newest restored change. Storage knew this and execution did not, so the driver once had to hold replies back. Now execution does it, with no help from the driver. 100,000 storm seeds with that guard off never hit it, which is why the race has its own replay.
- **Ask `may_release` after every storage step.** A snapshot of already durable state is stored without a `Durable` event. A driver that waited for one left accounts loaded for good in 16 of 2,000 seeds.
- **Ask `authority` at the moment it matters.** An earlier `Acquired`, or not having heard `Fenced`, proves nothing after a pause.
- **An unload can lose its lease on the way out.** The state is already stored by then, so the driver has to finish the unload when `Fenced` comes instead of `Released`.

## Not covered

- Crashes in the cluster close SQLite files cleanly. Torn writes are tested in `pkg/storage`, on one database at a time.
- Object listings are complete and stored bytes are never damaged.
