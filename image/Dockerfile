# Tools-only debug image for the PVC copy; scripts arrive via the pgcopy-scripts ConfigMap.
# Built on the cluster's own PG image so pg_controldata matches the data directory version.
ARG PG_IMAGE
FROM ${PG_IMAGE}

USER 0

RUN apt-get update \
 && apt-get install -y --no-install-recommends pv socat zstd tar coreutils findutils procps \
 && rm -rf /var/lib/apt/lists/*
