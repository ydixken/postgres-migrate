# postgres-migrate

Operator tooling that copies the data PVC of a hibernated CloudNativePG source primary into all three data PVCs of a hibernated target cluster.
It also builds a test pair of clusters, fills the source with pgbench data, and verifies the target afterwards against facts read from the source.

[TOC]

## Features

1. **Offline PVC copy**: both clusters stay hibernated while `pgcopy.sh copy` streams the source primary's volume into `/dst/1`, `/dst/2` and `/dst/3` at once.
2. **Parallel tar streams**: `send.sh` puts directories in stream 0 and bin-packs regular files over `PARALLEL` further streams, optionally compressed with zstd.
3. **Host-side tunnel**: `tunnel.sh` bridges the sender pod to the receiver pod through the operator host with one `kubectl port-forward` per side and one `socat` per stream.
4. **Explicit contexts**: every subcommand that changes cluster state refuses to run until both `SRC_CONTEXT` and `DST_CONTEXT` are set.
5. **Capacity preflight**: `pgcopy.sh preflight` checks tools, reachability, the CNPG CRD, the storage class, Longhorn disk space and node memory before anything is created.
6. **Copy verification**: `copy` compares sender and receiver manifests by size or sha256, and `verify` checks replication, snapshot facts and a write that must reach both replicas.
7. **Local tests**: `tests/render.sh` runs against kubectl stubs and `tests/smoke.sh` runs the real pod scripts and tunnel in podman, so neither needs a cluster.

## Structure

```sh
.
├── docs/                  # guides linked from this README
├── image/
│   └── Dockerfile         # debug image: the cluster's PG image plus pv, socat, zstd
├── manifests/             # envsubst templates rendered by pgcopy.sh
│   ├── namespaces.yaml    # source and target namespaces
│   ├── cluster-src.yaml   # source CNPG Cluster
│   ├── cluster-dst.yaml   # target CNPG Cluster, 3 instances
│   ├── datagen-job.yaml   # pgbench -I Job that fills the source
│   ├── debug-src.yaml     # pgcopy-src pod, mounts the source primary PVC
│   └── debug-dst.yaml     # pgcopy-dst pod, mounts the 3 target data PVCs
├── scripts/
│   ├── config.env         # every tunable, each overridable from the environment
│   ├── pgcopy.sh          # operator CLI, one subcommand per step
│   ├── tunnel.sh          # port-forwards and socat bridges on the operator host
│   └── pod/
│       ├── send.sh        # sender, runs in pgcopy-src
│       └── recv.sh        # receiver, runs in pgcopy-dst
├── tasks/                 # plan and lessons for agents working on this repo
└── tests/
    ├── render.sh          # pgcopy.sh self-checks against stubs
    └── smoke.sh           # end-to-end copy in podman
```

## Getting Started

1. Install the local tools that `pgcopy.sh preflight` checks for.
   `tunnel.sh` also needs `lsof`, which macOS includes.

    ```sh
    brew install kubectl socat jq gettext
    ```

2. Run the stub-based self-checks, which touch no cluster.

    ```sh
    bash tests/render.sh
    ```

3. Name the source and target contexts.
   Namespaces, cluster names and sizes come from `scripts/config.env` and can be overridden the same way.

    ```sh
    export SRC_CONTEXT=<source-context> DST_CONTEXT=<target-context>
    ```

4. Check what you are about to touch.
   Preflight is read-only and logs the contexts and namespaces it resolved.

    ```sh
    scripts/pgcopy.sh preflight
    ```

5. Continue with the steps in the [Runbook](docs/runbook.md).

> [!warning]
> The read-only commands `preflight`, `snapshot-facts` and `check-shutdown` use the current kubectl context when `SRC_CONTEXT` or `DST_CONTEXT` is unset.
> Before you run a later step, check the `src=` and `dst=` line that preflight prints.

## Commands

All `pgcopy.sh` subcommands read `scripts/config.env`.
A side argument is `src`, `dst` or, where shown, `both`.

- `scripts/pgcopy.sh preflight`: checks tools, contexts, CRD, storage class, and capacity unless a cluster already exists.
- `scripts/pgcopy.sh create`: applies the namespaces and both clusters and waits until they are healthy.
- `scripts/pgcopy.sh datagen`: runs the pgbench Job on the source and prints the database size.
- `scripts/pgcopy.sh snapshot-facts <src|dst>`: prints the system identifier, pgbench row counts, balance sum and database size.
- `scripts/pgcopy.sh hibernate <src|dst|both>`: sets `cnpg.io/hibernation=on` and waits for hibernation.
- `scripts/pgcopy.sh resume <src|dst|both>`: sets `cnpg.io/hibernation=off` and waits until healthy.
- `scripts/pgcopy.sh pull-secret`: creates the ghcr pull secret from `GHCR_USER` and `GHCR_TOKEN`, a no-op while `PULL_SECRET` is empty.
- `scripts/pgcopy.sh debug-up`: starts the `pgcopy-src` and `pgcopy-dst` pods on the hibernated clusters' PVCs.
- `scripts/pgcopy.sh check-shutdown`: requires `pg_controldata` to report the source as cleanly shut down.
- `scripts/pgcopy.sh prune --yes`: empties `/dst/1`, `/dst/2` and `/dst/3` in `pgcopy-dst`, keeping `lost+found`.
- `scripts/pgcopy.sh copy`: starts sender and receiver, brings the tunnel up, waits, and compares manifests.
- `scripts/pgcopy.sh debug-down`: deletes the debug pods and waits until their volumes are detached.
- `scripts/pgcopy.sh verify`: checks the target is 3/3 ready with 2 streaming replicas and the same snapshot facts as the source.
- `scripts/tunnel.sh up`: starts both port-forwards and one socat bridge per stream.
- `scripts/tunnel.sh down`: stops every recorded tunnel process.
- `scripts/tunnel.sh status`: lists the recorded tunnel processes and whether each is still running.

> [!caution]
> `prune --yes` deletes all data on the three target PVCs.
> It runs only when the target is hibernated and `pgcopy-dst` mounts exactly the target's data PVCs.

## Runbook

See the [Runbook](docs/runbook.md).

## Testing

See the [Testing guide](docs/testing.md).

<!-- markdownlint-disable-file MD013 -->
