#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RPC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ ! -f "${RPC_DIR}/ebin/workerd_rpc.app" ]]; then
  echo "Building workerd_rpc..." >&2
  make -C "${RPC_DIR}" build
fi

DIST_ARGS=()
if [[ -n "${RPC_NODE_NAME:-}" ]]; then
  DIST_MODE="${RPC_DIST_MODE:-name}"
  COOKIE="${RPC_COOKIE:-workerd_rpc_cluster_cookie}"
  if [[ "${DIST_MODE}" == "sname" ]]; then
    DIST_ARGS=(-sname "${RPC_NODE_NAME}" -setcookie "${COOKIE}")
  else
    DIST_ARGS=(-name "${RPC_NODE_NAME}" -setcookie "${COOKIE}")
  fi
elif [[ -n "${POD_IP:-}" && "${RPC_ENABLE_DIST:-false}" == "true" ]]; then
  PREFIX="${RPC_NODE_PREFIX:-workerd_rpc}"
  COOKIE="${RPC_COOKIE:-workerd_rpc_cluster_cookie}"
  DIST_ARGS=(-name "${PREFIX}@${POD_IP}" -setcookie "${COOKIE}")
fi

exec erl \
  -noshell \
  -noinput \
  +K true \
  +P 262144 \
  "${DIST_ARGS[@]}" \
  -pa "${RPC_DIR}/ebin" \
  -eval '
    case application:ensure_all_started(workerd_rpc) of
      {ok, _} ->
        logger:notice("workerd_rpc started on node=~p tcp_port=~p http_port=~p", [
          node(),
          workerd_rpc_tcp:port(),
          workerd_rpc_http:port()
        ]),
        receive stop -> init:stop(0) end;
      {error, Reason} ->
        io:format(standard_error, "Failed to start workerd_rpc: ~p~n", [Reason]),
        init:stop(1)
    end.
  '
