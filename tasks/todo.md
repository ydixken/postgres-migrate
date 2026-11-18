# Plan: PVC copy and verify

## WF1 build

- [x] scripts/config.env
- [x] image/Dockerfile
- [x] scripts/pod/send.sh and scripts/pod/recv.sh
- [x] scripts/tunnel.sh
- [x] scripts/pgcopy.sh
- [x] manifests/
- [x] tests/smoke.sh passes locally (positive and negative case)

## WF2 live run

- [x] preflight
- [x] create
- [x] datagen
- [x] hibernate
- [x] debug-up and check-shutdown
- [x] prune
- [x] copy
- [x] debug-down
- [x] resume
- [x] verify

## WF3 docs

- [x] README index and docs/ guides

## Wrap-up

- [x] Lint (shellcheck) and smoke test clean
- [x] Review recorded below

## Review

Both live runs ended with `verify ok`: target 3/3 ready, 2 streaming replicas, row counts and snapshot facts equal to the source.
The data set was 53.3 GB in `app` with 340 million `pgbench_accounts` rows, copied as about 54.9 GB in 1466 files.

- Run 1: `PARALLEL=8`, 873 s send, 62.9 MB/s. The copy command failed after the data was complete because a status read hung; we finished by hand and fixed the status read.
- Run 2: `PARALLEL=16`, 644 s send, 85.3 MB/s, ended by itself. Full copy command 663 s.
- Both runs: zstd level 1, about 2.6 GB on the wire (about 21:1), 3 of 3 manifests equal.

Open points:

- The `dtgvp` datagen default is untested at full scale. Both runs used server-side `G`, then `p` separately.
- Bottleneck evidence exists only for run 2: target Longhorn volume writes at 100% device busy. Run 1 has no device samples.
- The source and target test clusters are still running and need a teardown.

<!-- markdownlint-disable-file MD013 -->
