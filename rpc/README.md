# `rpc/` — Erlang/OTP RPC Layer (`workerd_rpc`)

Implements the supervised OTP 27+ RPC application (`workerd_rpc`) using pure OTP stdlib (zero external Hex dependencies; compiles via `erlc` and `rpc/Makefile`):
- Length-prefixed TCP JSON-RPC server (`:9090`)
- HTTP/1.1 bridge (`:8081`) for `workerd` `ExternalServer` wrapped bindings, KV, Queue, Tail ingestion, and SSE live streaming
- Built-in custom binding providers (`echo`, `kv`, `pubsub`, `redis`, `http_service`)
- ETS routing table & `pg` live tail fan-out

Build/test targets expected by root `Makefile`: `make -C rpc build` and `make -C rpc test`.
Contracts: see `../docs/PROTOCOL.md`.
