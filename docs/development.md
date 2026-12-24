# Development

Use `nix develop`, or review `.envrc` and run `direnv allow`. Before
committing, run:

```sh
cargo fmt --check
cargo clippy --offline --all-targets -- -D warnings
cargo test --offline
nixfmt --check flake.nix nix/*.nix tests/*.nix
nix flake check
```

The flake check covers every test. Tests on a live host or real GPU are
optional extras.

## Layout

| Path | Contents |
|---|---|
| `src/main.rs`, `src/help.rs` | Command dispatch and help |
| `src/client.rs`, `src/transfer.rs` | The client's SSH and rsync |
| `src/scheduler.rs`, `src/select.rs`, `src/batch.rs` | Dispatch, placement, arrays and dependencies |
| `src/queue.rs`, `src/jobs.rs` | The worker's queue, its supervisor and job controls |
| `src/snapshot.rs`, `src/criu.rs`, `src/hook.c`, `src/cuda.c` | DMTCP and CRIU checkpoints |
| `src/bin/compute-keeper.rs`, `src/keeper.rs` | The CRIU helper that holds capabilities |
| `src/landlock.rs`, `src/gate.rs` | The job sandbox and the SSH forced command |
| `src/pressure.rs`, `src/resources.rs` | The resource monitor and admission |
| `nix/nixos.nix`, `nix/scheduler.nix`, `nix/home-manager.nix` | Modules |
| `nix/*-test.nix` | NixOS virtual machine tests |

[AGENTS.md](../AGENTS.md) records design decisions and invariants in more
detail.

## Tests

`cargo test` covers units and runs local queues in `tests/`. The package
build runs it again in the Nix sandbox.

The Python tests drive the packaged binary with DMTCP. The `local` virtual
machine test runs both as an ordinary user. You can also run them on a
development host, against its own kernel, filesystem and Nix daemon:

```sh
nix build
python3 tests/nix.py ./result/bin/compute
python3 tests/recovery.py ./result/bin/compute
```

Use Python from `nix develop`. The tests keep their queues in
`~/.cache`, or in `COMPUTE_TEST_DIR`, since jobs cannot write to `/tmp`
when the queue lives there. On a host that is itself a worker, tests that
drain a queue set `COMPUTE_CAPACITY` to an empty policy, or the host's
monitor holds them.

- `tests/nix.py` runs a checkpointed job in each of the three Nix modes,
  building the project in `tests/nix-project.nix`.
- `tests/recovery.py` needs a short, reflink-capable path outside `/tmp`
  and unprivileged user namespaces. In isolated queues, it interrupts
  jobs repeatedly, restores one after a simulated reboot with its clocks
  continued, and checks a job with a child process, a failed image, a
  child's lost image and a memory hold that checkpoints only the chosen
  job. `nix develop` turns off address randomization, which crashes
  programs that a DMTCP job runs, so the test turns it back on. Given an
  earlier build as a second argument, it interrupts a job under that
  build and restores it under the first. Only a live run can do that.

## Virtual machine tests

`nix flake check` builds the package and generated units, then boots
NixOS virtual machines with KVM. Run one alone with
`nix build -L .#checks.x86_64-linux.NAME`.

| Check | Covers |
|---|---|
| `vm` | A queue on Btrfs: path activation, planned stops, failed snapshots and checkpoints, crashes, reboots, disk quotas and multi-process jobs |
| `criu` | CRIU jobs without a GPU: capabilities, stops, crashes, reboots, pause, cancel and tampered images |
| `gpu` | The GPU queue with real CRIU and a test double for the CUDA driver, including automatic parking and recovery after a fresh boot |
| `ssh` | A client, scheduler and two workers over real OpenSSH and rsync: staging, fetching, placement, lost connections and a signed Nix package |
| `power` | Returning a worker that compute woke to power-off or suspension, with a job, a login and an RTC alarm |
| `local` | The Python tests as an ordinary user, with a queue that takes the reflink backend and the pinned nixpkgs offline |
| `module` | Module evaluation and generated configuration |

## GPU hardware

The flake checks never touch a real GPU.

- `nix run .#cuda-experiment` runs the CUDA experiments in
  [experiments/cuda](../experiments/cuda/README.md) on a host with an
  NVIDIA GPU. Its `pause` arm needs no capabilities, but runs only where
  `/proc` hides other processes, so run it in a transient unit with
  `ProtectProc=invisible` as that page shows.
- `nix run .#gpu-vm -- 0000:03:00.0` runs the `gpu` test with the real
  CUDA counter and NVIDIA driver. Substitute the PCI address of a spare,
  non-boot NVIDIA GPU already bound to `vfio-pci`. The runner checks the
  binding and never detaches devices. The host needs KVM, a viable VFIO
  group and enough locked memory for an 8 GiB guest. The GPU must support
  the open NVIDIA driver, CUDA checkpoints and device reset.
