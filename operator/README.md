# `operator/` — Go Kubernetes Operator

Implements the Kubernetes controller manager for `workerd.io/v1alpha1` CRDs (`Worker`, `CustomBinding`, `WorkerdCluster`), Cap'n Proto `config.capnp` generation, `Deployment`/`Service`/`Secret` reconciliation, and Erlang TCP RPC sync (`:9090`).

Entrypoint expected by root `Makefile`: `./cmd/operator` (module `operator/go.mod`).
Contracts: see `../docs/PROTOCOL.md` and `../docs/WORKERD_SPEC.md`.
