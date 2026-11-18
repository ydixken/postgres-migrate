# PVC copy runbook

This runbook copies the PostgreSQL data of a source cluster into the three instances of a target cluster, both managed by the CloudNativePG (CNPG) operator.
Both clusters stay stopped during the copy, and all data goes through the machine where you run the tool.

[TOC]

For the features and the repository layout, see the [README](../README.md).

## Terms

- **PVC**: a PersistentVolumeClaim.
    A pod uses a PVC to mount a storage volume.
- **PGDATA**: the PostgreSQL data directory.
    CNPG keeps it on the PVC with the label `cnpg.io/pvcRole=PG_DATA`, the data PVC.
- **WAL**: the write-ahead log.
    PostgreSQL writes each change to the WAL before it changes the data files.
- **Primary**: the instance of a cluster that accepts writes.
- **Replica**: a read-only instance that receives the WAL of the primary over a network stream.
- **Hibernation**: a CNPG state that the `cnpg.io/hibernation` annotation controls.
    CNPG shuts down PostgreSQL, deletes the instance pods, and keeps the PVCs.
- **Port-forward**: `kubectl port-forward` connects a local TCP port to a port in a pod, through the Kubernetes API server.
- **Operator host**: the machine where you run `pgcopy.sh`.

## Getting Started

This path runs a full test copy between two clusters that the tool creates.
For a real migration, skip `create` and `datagen`.
Set `SRC_NS`, `DST_NS`, `SRC_CLUSTER` and `DST_CLUSTER` in `scripts/config.env` to your namespaces and clusters.

1. List your kube contexts.

    ```sh
    kubectl config get-contexts
    ```

2. Set the source and target contexts.
    If both clusters are in one Kubernetes cluster, use the same name twice.

    ```sh
    export SRC_CONTEXT=<source-context> DST_CONTEXT=<target-context>
    ```

3. Run the preflight checks.

    ```sh
    ./scripts/pgcopy.sh preflight
    ```

4. Read the `src=` and `dst=` line in the output.
    Stop if a context or a namespace is not the one you expect.

5. Do the steps in [Procedure](#procedure) in the given order.

## Commands

All commands read `scripts/config.env`.
Run `./scripts/pgcopy.sh` without arguments to see the usage.

Check out these **examples**:

- Run one step of the procedure.

    ```sh
    ./scripts/pgcopy.sh preflight
    ```

- Hibernate or resume one side or both.

    ```sh
    ./scripts/pgcopy.sh hibernate both
    ./scripts/pgcopy.sh resume dst
    ```

- Show or stop the tunnel processes on the operator host.
    `copy` starts and stops the tunnel itself.

    ```sh
    ./scripts/tunnel.sh status
    ./scripts/tunnel.sh down
    ```

- Run the tests and the linter.
    `smoke.sh` needs podman.

    ```sh
    tests/render.sh
    tests/smoke.sh
    shellcheck -x scripts/*.sh scripts/pod/*.sh scripts/config.env tests/*.sh
    ```

## Scope

The tool copies one PVC: the data PVC of the source primary.
It writes that data to the three data PVCs of the target cluster.
The target cluster must have exactly three instances.
The source and the target can be in two kube contexts or in one.

The operator host carries every byte of the copy.
The sender runs in the debug pod `pgcopy-src`, and the receiver runs in the debug pod `pgcopy-dst`.
One `kubectl port-forward` per side connects the operator host to each debug pod.
One `socat` process per stream connects the two port-forwards.
With `COMPRESS=zstd`, the sender compresses each stream before it leaves the pod.

The tool does not copy WAL volumes, tablespace volumes, backups, or the WAL archive.

## Prerequisites

### Operator host

- `bash` (3.2 or later), `kubectl`, `socat`, `jq`, `envsubst` and `lsof`.
- Network access to the API server of both contexts for the full duration of the copy.

`preflight` checks `kubectl`, `socat`, `jq` and `envsubst`.
`tunnel.sh up` checks `socat` and `lsof`.

### Kubernetes access

Your kube user needs these permissions in the source namespace and in the target namespace:

- Get and annotate the CNPG `Cluster` (`hibernate`, `resume`, and the reads of every step).
- Get, list and watch pods (`kubectl wait` in `debug-up`).
- Get and list PVCs.
- Apply and delete pods and ConfigMaps (`debug-up`, `debug-down`).
- Apply Secrets (`pull-secret`, only when `PULL_SECRET` has a value).
- Run `kubectl exec` in the debug pods and in the CNPG instance pods (`snapshot-facts`, `check-shutdown`, `prune`, `copy`, `verify`).
- Run `kubectl port-forward` to the debug pods (`copy`).

The test steps need more:

- `create` applies Namespaces, which are cluster-scoped, and the two CNPG `Cluster` objects.
- `datagen` gets, applies and deletes jobs, and reads the logs of a failed job.
- `datagen` runs `kubectl exec` in the source primary to print the database size.

Some commands read cluster-scoped objects:

- `preflight` reads `/readyz`, the CRD `clusters.postgresql.cnpg.io`, the storage class, nodes, and pods in all namespaces.
- `preflight` also reads Longhorn nodes and settings in the namespace `longhorn-system`.
- `debug-down` reads `VolumeAttachments`.

### CNPG and PostgreSQL

- We tested with the CNPG operator 1.30.0.
- Both clusters must run the same PostgreSQL image (`PG_IMAGE`).
- Build the debug image (`DEBUG_IMAGE`) on that same `PG_IMAGE`, so that `pg_controldata` can read the data directory.
- The source must not use `walStorage` or tablespaces.
    `send.sh` stops before it opens a stream port if `pg_wal` is a symlink.
    It also stops if an entry in `pg_tblspc` is a symlink that points outside `/src`, the mount of the source PVC.
- Disable backups and WAL archiving on the target before you resume it.
    See [Backups and the WAL archive](#what-about-backups-and-the-wal-archive).

### Storage and memory

- Each target data PVC must hold the full source data directory.
- `preflight` checks Longhorn space for six volumes of `PVC_SIZE` (three source, three target).
- `preflight` checks that the three instances of each cluster fit on distinct nodes with `PG_MEM_REQUEST`.
- `preflight` skips both capacity checks when a cluster already exists.
    They apply only before `create`.

## Configuration

Set each knob as an environment variable, or change its default in `scripts/config.env`.

### Clusters

- `SRC_CONTEXT`, `DST_CONTEXT`: kube contexts.
    No default.
    Commands that change state refuse to run without both.
- `SRC_NS`, `DST_NS`: namespaces.
    Defaults `pgcopy-src` and `pgcopy-dst`.
- `SRC_CLUSTER`, `DST_CLUSTER`: CNPG cluster names.
    Defaults `pg-src` and `pg-dst`.

### Images

- `PG_IMAGE`: the PostgreSQL image of both clusters, pinned to a digest.
- `DEBUG_IMAGE`: the tools image for the two debug pods.
- `PULL_SECRET`: image pull secret name for the debug pods.
    Empty means no pull secret.

### Test clusters only

- `STORAGE_CLASS`, `PVC_SIZE`: storage of the clusters that `create` makes.
    `preflight` also uses them.
- `PG_CPU_REQUEST`, `PG_MEM_REQUEST`, `PG_MEM_LIMIT`: instance resources.
- `PGBENCH_SCALE`: pgbench scale for `datagen`.
    Default 3300.
    In the measured runs, scale 3400 gave an `app` database of 53.3 GB.
- `PGBENCH_INIT_STEPS`: pgbench `-I` steps for `datagen`.
    Default `dtgvp`.

### Copy settings

- `PARALLEL`: number of file streams.
    Default 8.
    The copy uses `PARALLEL + 1` ports, because stream 0 carries the directories.
- `COMPRESS`: `none` or `zstd`.
    Default `none`.
- `ZSTD_LEVEL`: zstd level 1 to 19.
    Default 1.
- `BASE_PORT`: first stream port in the pods.
    Default 9000.
- `SRC_LOCAL_BASE`, `DST_LOCAL_BASE`: first local port of each port-forward.
    Defaults 19000 and 29000.
- `VERIFY`: `size` or `sha256`.
    Default `size`.
- `STATE_DIR`: local directory for tunnel state and the copied manifests.

## Procedure

> [!caution]
> `prune --yes` deletes all data on the three target PVCs.
> Before each step that changes state, read the `src=` and `dst=` line that `pgcopy.sh` prints first.
> Stop if a context or a namespace is not the one you expect.

Export `SRC_CONTEXT` and `DST_CONTEXT` before step 1.
Do the steps in this order.

1. Run the preflight checks.

    ```sh
    ./scripts/pgcopy.sh preflight
    ```

    Expect `preflight ok`.
    On existing clusters, expect a `SKIP capacity checks` line.

2. Create the test clusters (test only).

    ```sh
    ./scripts/pgcopy.sh create
    ```

    The command waits until both clusters are healthy.

3. Load the test data into the source (test only).

    ```sh
    ./scripts/pgcopy.sh datagen
    ```

    The command prints the size of the `app` database when the job completes.

4. Record the facts of the source while it runs.

    ```sh
    ./scripts/pgcopy.sh snapshot-facts src
    ```

    The output is your record of the source before the copy.
    `verify` does not read this output.
    In step 13, `verify` reads the facts again from the running source and from the target, and compares them.

5. Hibernate both clusters.

    ```sh
    ./scripts/pgcopy.sh hibernate both
    ```

    The command waits for the `cnpg.io/hibernation` condition and for zero instance pods on each side.

6. If `PULL_SECRET` has a value, create the pull secret in both namespaces.
    With an empty `PULL_SECRET`, the command does nothing.

    ```sh
    GHCR_USER=<user> GHCR_TOKEN=<token> ./scripts/pgcopy.sh pull-secret
    ```

7. Start the two debug pods.

    ```sh
    ./scripts/pgcopy.sh debug-up
    ```

    `pgcopy-src` mounts the source primary PVC read-only.
    `pgcopy-dst` mounts the three target PVCs.

8. Make sure that the source shut down cleanly.

    ```sh
    ./scripts/pgcopy.sh check-shutdown
    ```

    Expect `source cluster state: shut down`.
    Do not continue on any other state.

9. Delete the data on the target PVCs.

    ```sh
    ./scripts/pgcopy.sh prune --yes
    ```

    Only `lost+found` stays on each target PVC.

10. Copy the data.

    ```sh
    ./scripts/pgcopy.sh copy
    ```

    The command ends with a `copied <bytes> bytes in <s> s` line.
    It fails if a manifest differs, or if a cluster is not offline after the copy.

11. Delete the debug pods.

    ```sh
    ./scripts/pgcopy.sh debug-down
    ```

    The command waits until no `VolumeAttachment` refers to the data volume of the source primary or to the three data volumes of the target.

12. Resume both clusters.

    > [!warning]
    > Disable backups and WAL archiving on the target before you resume it.
    > The target has the same `system_identifier` and timeline as the source.
    > If both clusters archive WAL to the same location, they write WAL files with the same names.
    > The `Cluster` manifests that `create` applies have no backup or WAL archive settings.

    ```sh
    ./scripts/pgcopy.sh resume both
    ```

    The command waits until each cluster is healthy.

13. Check the target.

    ```sh
    ./scripts/pgcopy.sh verify
    ```

    Expect `verify ok`.

> [!important]
> `snapshot-facts` and `verify` count rows in the pgbench tables of the `app` database.
> On a database without those tables, both commands fail.
> For real data, compare your own row counts between source and target after step 12.

## What to expect at each step

The values below come from the two test runs in [Measured results](#measured-results).

- `hibernate both`: 11 s in run 1, 21 s in run 2.
- `debug-up`: 19 s in run 1, 17 s in run 2.
    In both runs, both debug pods ran on node `cat-quea0pho`.
- `check-shutdown`: run 2 reported `shut down`.
    The run 1 evidence does not include this step.
- `prune --yes`: under 1 s in run 1, 1.3 s in run 2.
    In run 2, `du` showed 52G on each target PVC before the prune.
- `copy`: the send time was 873 s in run 1 (`PARALLEL=8`) and 644 s in run 2 (`PARALLEL=16`).
    In run 2, the full command took 663 s.
    In run 1, the command failed after the data was complete.
    See [Measured results](#measured-results).
- `debug-down`: 12 s in run 1, 17 s in run 2.
- `resume both`: 142 s in both runs.
- `verify`: 235 s in run 1, 222 s in run 2.
    In run 2, most of this time was `count(*)` over 340 million rows on each side.

On `resume`, CNPG starts the target primary from the copied data.
The log of the primary shows that the database system was shut down at the hibernation time.
No crash recovery runs.

CNPG then runs `pg_rewind` on each target replica.
The log shows `source and target cluster are on the same timeline` and `no rewind required`.
CNPG then demotes the replica, and the replica enters standby mode.
The replica reaches a consistent state and streams WAL from the primary on timeline 1.

After `resume`, the source and the target have the same `system_identifier`.

Some log lines are normal during `resume`:

- `TLS handshake error ... no certificates configured`, from a probe while the instance starts.
- `Refusing to restore future timeline history file`.

The API server can also return a TLS handshake timeout.
Such timeouts occurred in both runs, and no step failed because of them.

## Rollback

The copy does not write to the source.
`pgcopy-src` mounts the source PVC read-only, and the source stays hibernated.

To abort and return the source to service:

1. Stop the copy with Ctrl-C if it runs.
    The command stops the tunnel and the processes in both pods.

2. Delete the debug pods.

    ```sh
    ./scripts/pgcopy.sh debug-down
    ```

3. Resume the source.

    ```sh
    ./scripts/pgcopy.sh resume src
    ```

To try the target again after a failure:

1. Hibernate the target if it runs.

    ```sh
    ./scripts/pgcopy.sh hibernate dst
    ```

2. Do the procedure again from step 7 (`debug-up`).
    Step 9 (`prune --yes`) deletes the incomplete data before the new copy.

> [!warning]
> Do not resume the target after a failed copy.
> The data on its PVCs is incomplete.

## Measured results

We measured two runs on 2026-11-18.
Both runs copied the same pgbench data set, at scale 3400.

### Environment

- Source and target were in one Kubernetes cluster.
    In both runs, the two debug pods ran on the same node, `cat-quea0pho`.
- We did not record the Kubernetes version.
- CNPG operator 1.30.0, PostgreSQL 18.4 (the `PG_IMAGE` default).
- Storage class `longhorn-e2e-ephemeral`, PVCs of 80Gi.
- In run 1, instance `-1` of both clusters ran on node `cat-quea0pho`, `-2` on `cat-hahghie3`, and `-3` on `cat-aikaigh2`.

### Data set

- `app` database: 53,320,554,175 bytes in both runs.
- `pgbench_accounts`: 340,000,000 rows in both runs.

### Copy timings

| Value              | Run 1          | Run 2          |
|--------------------|----------------|----------------|
| `PARALLEL`         | 8              | 16             |
| `COMPRESS`         | zstd           | zstd           |
| `ZSTD_LEVEL`       | 1              | 1              |
| Payload bytes      | 54,939,154,948 | 54,905,600,516 |
| Files              | 1466           | not recorded   |
| Send time          | 873 s          | 644 s          |
| Receive time       | 889 s          | 656 s          |
| Payload throughput | 62.9 MB/s      | 85.3 MB/s      |
| Wire bytes         | about 2.6 GB   | about 2.6 GB   |
| Compression ratio  | about 21:1     | about 21:1     |
| Manifests equal    | 3 of 3         | 3 of 3         |

Payload throughput is the payload bytes divided by the send time.

In run 1, the copy command failed after the data was complete.
A status read with `kubectl exec` hung.
The exec then exited with an error, and the command failed with `cannot read send.status`.
We finished that run by hand and fixed the status read.
Run 2 used the fixed command and ended by itself.

In run 2, the streams did not finish together.
Streams 2 to 10 finished between 9:05 and 9:38 after the start.
Stream 1 and streams 11 to 16 finished between 10:41 and 10:44 after the start.

### Where is the bottleneck?

Only run 2 has device samples.
The values in this list are samples taken during the copy, not averages over the full copy.

- Each of the three target volumes wrote at 71 MB/s to 77 MB/s, with the device 100% busy.
    Together, that is about 219 MB/s.
- The source volume read at 102 MB/s, with the device 20% busy.
- Node CPU was between 25% and 34%, with a median iowait of 44%.

Over the send time, the wire carried about 4.1 MB/s in total.

From these samples, the bottleneck in run 2 was the writes to the target Longhorn volumes.
CPU, the network and the source read were not the bottleneck.

Run 1 has no device samples.
We did not investigate what limited run 1.

## FAQ

### Why does the tool not support walStorage or tablespaces?

The debug pod mounts only the data PVC.
With `walStorage` or tablespaces, `pg_wal` or entries in `pg_tblspc` are symlinks to other volumes.
tar copies a symlink as a link, so the data on the other volume would not arrive.
`send.sh` stops with an error before it opens a stream port in two cases:

- `pg_wal` is a symlink.
- An entry in `pg_tblspc` is a symlink that points outside `/src`, the mount of the source PVC.

### Can the source and the target run different PostgreSQL versions?

No.
The data directory format belongs to one PostgreSQL major version.
Use the same `PG_IMAGE` on both sides.
For a version change, use another method, for example `pg_upgrade` or logical replication.

### What about backups and the WAL archive?

The tool does not copy backups or the WAL archive.
After the copy, the target has the same `system_identifier` and timeline as the source.
If both clusters archive WAL to the same location, they write files with the same names.
Disable backups and WAL archiving on the target before `resume`.
After `verify`, configure a new and separate backup location for the target.

### What happens to replication slots?

`send.sh` copies `pg_replslot` as an empty directory.
No slot of the source exists on the target.
If the source had slots for external consumers, for example logical replication, create them again on the target.

### Why copy into all three PVCs, and not let CNPG clone the replicas with pg_basebackup?

The sender reads the source PVC once.
The receiver writes each stream to the three target PVCs at the same time.
On `resume`, the two replicas need no rewind and stream from the primary at once.

With `pg_basebackup`, CNPG would copy the full data set again for each replica after `resume`.
We did not measure that method.

### How do I make the copy faster?

- `PARALLEL` sets the number of file streams.
    Run 1 used 8 streams at 62.9 MB/s.
    Run 2 used 16 streams at 85.3 MB/s.
- `COMPRESS=zstd` cuts the bytes that go through the operator host.
    pgbench data compressed about 21:1.
    Real data can compress less.
- `ZSTD_LEVEL` above 1 uses more CPU in the sender.
    We did not measure other levels.

Before you change a knob, find the bottleneck.
In run 2, the target volume writes were the bottleneck.
More streams or more compression do not make those writes faster.

### What are the limits of kubectl port-forward?

All copy traffic goes through the API server of each context.
The copy uses two port-forwards, each with `PARALLEL + 1` ports.
If a port-forward stops during the copy, the copy fails.
The tool does not start a port-forward again.

Status reads during the copy retry on a slow or failing API server.
Each try stops after 60 s, with up to 5 tries.

### Can a failed copy continue from where it stopped?

No.
Run `prune --yes`.
Then run `copy` again.
The copy stops the tunnel and the processes in both pods when it fails or when you interrupt it.

### Why is the datagen default dtgvp?

On PostgreSQL 18 with data checksums, the server-side step `G` followed by `v` wrote about twice the heap size as WAL.
A replication slot held that WAL, and the source volume filled.
The client-side step `g` loads with `COPY FREEZE`, so `v` writes almost no WAL.

The data of both measured runs came from the server-side step `G`, followed by `p` in a separate run.
We did not run `dtgvp` at full scale.

### How do I copy between two Kubernetes clusters?

Set `SRC_CONTEXT` and `DST_CONTEXT` to two contexts.
The operator host connects to both API servers, and `socat` bridges the streams between them.
The bandwidth from the operator host to both API servers then limits the copy.
Both measured runs used one Kubernetes cluster.

### What does the cnpg.io/hibernation annotation do?

`hibernate` sets `cnpg.io/hibernation=on` on the CNPG `Cluster`.
CNPG then shuts down PostgreSQL, deletes the instance pods and keeps the PVCs.
`hibernate` waits for the `cnpg.io/hibernation` condition with reason `Hibernated` and for zero instance pods.
`resume` sets `cnpg.io/hibernation=off` and waits until the cluster is healthy.

### How does the tool check the copy?

`copy` compares a manifest of the source with the manifest of each target PVC.
The manifest holds the type, mode, owner, size and path of each file.
With `VERIFY=sha256`, the copy also compares a sha256 list of all files.
That reads all data again on both sides, so the copy takes longer.

`verify` then checks the running target:

- the target is healthy with 3 of 3 instances
- 2 replicas stream from the primary
- the facts of source and target are equal
- a test write on the primary is visible on both replicas

`verify` reads the facts from the running source, so resume the source first.

<!-- markdownlint-disable-file MD013 -->
