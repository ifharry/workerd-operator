#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RPC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ ! -f "${RPC_DIR}/ebin/workerd_rpc.app" ]]; then
  echo "Building workerd_rpc..." >&2
  make -C "${RPC_DIR}" build
fi

NODE_NAME="${RPC_NODE_NAME:-${ERLANG_NODE_NAME:-}}"
COOKIE="${RPC_COOKIE:-${ERLANG_COOKIE:-workerd_rpc_cluster_cookie}}"
DIST_PORT_MIN="${ERLANG_DIST_PORT_MIN:-9100}"
DIST_PORT_MAX="${ERLANG_DIST_PORT_MAX:-9100}"

DIST_ARGS=()
if [[ -n "${NODE_NAME}" ]]; then
  DIST_MODE="${RPC_DIST_MODE:-name}"
  if [[ "${DIST_MODE}" == "sname" ]]; then
    DIST_ARGS=(-sname "${NODE_NAME}" -setcookie "${COOKIE}")
  else
    DIST_ARGS=(-name "${NODE_NAME}" -setcookie "${COOKIE}")
  fi
  DIST_ARGS+=(-kernel inet_dist_listen_min "${DIST_PORT_MIN}" inet_dist_listen_max "${DIST_PORT_MAX}")
elif [[ -n "${POD_IP:-}" && "${RPC_ENABLE_DIST:-false}" == "true" ]]; then
  PREFIX="${RPC_NODE_PREFIX:-workerd_rpc}"
  DIST_ARGS=(-name "${PREFIX}@${POD_IP}" -setcookie "${COOKIE}" -kernel inet_dist_listen_min "${DIST_PORT_MIN}" inet_dist_listen_max "${DIST_PORT_MAX}")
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
