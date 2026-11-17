# Plan: PVC copy and verify

## WF1 build

- [ ] scripts/config.env
- [ ] image/Dockerfile
- [ ] scripts/pod/send.sh and scripts/pod/recv.sh
- [ ] scripts/tunnel.sh
- [ ] scripts/pgcopy.sh
- [ ] manifests/
- [ ] tests/smoke.sh passes locally (positive and negative case)

## WF2 live run

- [ ] preflight
- [ ] create
- [ ] datagen
- [ ] hibernate
- [ ] debug-up and check-shutdown
- [ ] prune
- [ ] copy
- [ ] debug-down
- [ ] resume
- [ ] verify

## WF3 docs

- [ ] README index and docs/ guides

## Wrap-up

- [ ] Lint (shellcheck) and smoke test clean
- [ ] Review recorded below
