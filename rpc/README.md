# `rpc/` — Erlang/OTP RPC Layer (`workerd_rpc`)

Implements the supervised OTP 27–29 RPC application (`workerd_rpc`) using pure OTP stdlib (zero external Hex dependencies; compiles via `erlc` and `rpc/Makefile`):
- Length-prefixed `{packet, 4}` TCP JSON-RPC server (`:9090`)
- Pure-Erlang HTTP/1.1 + SSE bridge (`:8081`) for `workerd` `ExternalServer` wrapped bindings, KV, Queue, Tail ingestion, and live SSE streaming
- Fault-isolated custom binding dispatcher (`workerd_rpc_binding` behaviour) with built-in `echo`, `kv`, `pubsub`, `redis` (RESP2 TCP + `memory://`), and `http_service` providers
- ETS routing/binding/KV registry with distributed Erlang cluster replication (`pg` + DNS headless service discovery) and live `pg` tail fan-out + ring buffer

## Quick Commands
- Build: `make -C rpc build`
- Test (unit + integration + 2-node cluster): `make -C rpc test`
- Run locally: `./rpc/scripts/start.sh`

See [../docs/ERLANG_RPC.md](../docs/ERLANG_RPC.md) for architecture, configuration, and OTP 29 learnings, and [../docs/PROTOCOL.md](../docs/PROTOCOL.md) for shared wire contracts.
