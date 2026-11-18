# Lessons

- On any failed step, retry once at xhigh effort; a second failure stops and re-plans.
- Preflight checks only apply before `create`; skip them when the clusters exist instead of modelling partial state, because the model drifts from the real cluster.
- On PG18 with data checksums, server-side pgbench `G` then `v` writes about 2x the heap as WAL and replica slots retain it; size datagen and volumes for that, or load client-side with `g`.
- Commit only after lint and tests pass, never chained after them with `;`, because a chained commit once landed after a failed shellcheck.
- Size CNPG requests against requestable (allocatable minus already requested) memory on shared clusters, because node capacity overstates what the scheduler will grant.

<!-- markdownlint-disable-file MD013 -->
