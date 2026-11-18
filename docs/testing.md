# Testing

Both tests run on the operator host and never reach a Kubernetes cluster.
`tests/render.sh` checks `pgcopy.sh` logic against stubs in a few seconds.
`tests/smoke.sh` runs the real pod scripts and `tunnel.sh` in podman containers, which takes a few minutes.

## What do you need installed?

- `bash`, `envsubst` and `jq` for `tests/render.sh`.
- `podman` with a running machine, `socat` and `lsof` for `tests/smoke.sh`.
- `shellcheck` for the lint step.

On macOS, Homebrew provides all of them:

```sh
brew install podman socat jq gettext shellcheck
podman machine init
podman machine start
```

## How do you run the tests locally?

1. Lint every script, following the `source` lines into `config.env`.

    ```sh
    shellcheck -x scripts/*.sh scripts/pod/*.sh scripts/config.env tests/*.sh
    ```

2. Run the stub-based self-checks.
   The last line is `[render] PASS`.

    ```sh
    bash tests/render.sh
    ```

3. Run the podman end-to-end test.
   The last line is `[smoke] PASS`.

    ```sh
    bash tests/smoke.sh
    ```

A failing check prints `FAIL:` with the reason and exits non-zero.
On failure, `smoke.sh` also prints the last lines of the sender and receiver logs.

> [!note]
> `smoke.sh` builds `localhost/pgcopy-debug:smoke` from `image/Dockerfile` on top of `PG_IMAGE`, so the first run pulls the PostgreSQL base image.
> It never pulls the debug image from ghcr.

## What does `tests/render.sh` prove?

It sources `scripts/pgcopy.sh` with stub `kubectl` and `ps` commands first on `PATH`, so no check can reach a real cluster.
It checks that:

- runtime PVC names land in the rendered debug pods in volume order
- subcommands that change cluster state refuse to run without both `SRC_CONTEXT` and `DST_CONTEXT`
- `assert_offline` notices any active CNPG pod
- `read_status` reports a vanished pod script as a failure and retries a failing or hung `kubectl` a bounded number of times
- `assert_tunnel_alive` requires both port-forwards
- an empty `PULL_SECRET` renders no `imagePullSecrets`
- `check_longhorn_space` and `check_node_memory` count slots by Longhorn's and the scheduler's rules
- `preflight` skips both capacity checks once either cluster exists, and a failed lookup never counts as absent
- the datagen Job runs `pgbench -I` with `PGBENCH_INIT_STEPS`, which must be made of `dtgGvpf`

## What does `tests/smoke.sh` prove?

It runs `send.sh` and `recv.sh` in two podman containers and joins them with `tunnel.sh` in its published-ports mode (`TUNNEL_SKIP_PORTFORWARD=1`).
It runs three cases in order:

1. **Rejection**: `send.sh` refuses a symlinked `pg_wal` or a tablespace outside the volume before it opens any listener.
2. **Positive**: a generated source volume with real owners, modes, symlinks and planted runtime files is copied into three destinations.
   Each destination is compared with the source by its own `find` and `sha256sum` listing, not by the tools' manifests.
   Excluded runtime files must be absent, and their directories must exist but be empty.
3. **Negative**: one bridge `socat` is killed mid-stream, and `recv.sh` must exit non-zero and write `fail` to `recv.status`.

These environment variables change a smoke run:

- `PARALLEL` sets the number of file streams, 3 by default here.
- `COMPRESS` is `none` or `zstd`.
- `SMOKE_TIMEOUT` is how long `send.sh` and `recv.sh` may take to finish, in seconds, 600 by default.
- `SRC_LOCAL_BASE` and `DST_LOCAL_BASE` move the published host ports.

Check out these **examples**:

- Run the copy with zstd compression.

    ```sh
    COMPRESS=zstd bash tests/smoke.sh
    ```

- Move the host ports when the defaults from `config.env` are taken.

    ```sh
    SRC_LOCAL_BASE=39000 DST_LOCAL_BASE=49000 bash tests/smoke.sh
    ```

> [!warning]
> `smoke.sh` removes any containers and podman volumes named `pgcopy-smoke-*` before and after the run.
> Keep that prefix free for the test.

<!-- markdownlint-disable-file MD013 -->
