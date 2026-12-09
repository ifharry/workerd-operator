package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// AnalyticsSQLBindingModule is the internal workerd extension module specifier
	// for Cloudflare Workers Analytics SQL bindings ([analytics], types: analytics_sql, analytics).
	AnalyticsSQLBindingModule = "workerd-operator:analytics_sql-binding"

	// AnalyticsSQLBindingFile is the extension filename materialized under <BaseDir>/extensions/.
	AnalyticsSQLBindingFile = "analytics_sql-binding.js"
)

// AnalyticsSQLBindingShimJS is the internal ES module shim ("workerd-operator:analytics_sql-binding")
// implementing Cloudflare's Analytics SQL JS API:
//   - env.ANALYTICS.query(sql, params?) / env.ANALYTICS.query({ query, params?, database?, format?, settings? })
//   - env.ANALYTICS.exec(sql, params?)  / env.ANALYTICS.exec({ sql, params?, database?, settings? })
//   - env.ANALYTICS.datasets(opts?)
//
// Dispatches over the Erlang RPC HTTP bridge (POST /rpc/v1/native/analytics_sql/:op) to the
// real ClickHouse downstream connector (workerd_binding_analytics_sql).
const AnalyticsSQLBindingShimJS = `// Internal extension module: "workerd-operator:analytics_sql-binding" (internal = true)
export default function createAnalyticsSQLBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/analytics_sql";
  const defaultDatabase = (meta && meta.database) || "";

  const callRPC = async (op, payload) => {
    const res = await rpc.fetch(baseUrl + "/" + op, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String((meta && meta.worker) || ""),
        "x-worker-namespace": String((meta && meta.namespace) || "default"),
        "x-binding-name": String((meta && meta.bindingName) || "ANALYTICS"),
      },
      body: JSON.stringify(payload || {}),
    });

    const text = await res.text();
    let envelope = null;
    try {
      envelope = text ? JSON.parse(text) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || (envelope && envelope.ok === false)) {
      const errObj = envelope && envelope.error ? envelope.error : null;
      const msg =
        (errObj && errObj.message) ||
        ("AnalyticsSQL." + op + " failed (HTTP " + res.status + "): " + text);
      const err = new Error(msg);
      if (errObj && errObj.code) {
        err.code = errObj.code;
      }
      err.status = res.status;
      throw err;
    }

    return envelope && "result" in envelope ? envelope.result : envelope;
  };

  const buildQueryPayload = (sqlOrOpts, params) => {
    if (typeof sqlOrOpts === "string") {
      const payload = { query: sqlOrOpts };
      if (params !== undefined) payload.params = params;
      if (defaultDatabase) payload.database = defaultDatabase;
      return payload;
    }
    if (sqlOrOpts && typeof sqlOrOpts === "object") {
      const payload = {
        query: sqlOrOpts.query !== undefined ? String(sqlOrOpts.query) : String(sqlOrOpts.sql || ""),
      };
      if (sqlOrOpts.params !== undefined) {
        payload.params = sqlOrOpts.params;
      } else if (params !== undefined) {
        payload.params = params;
      }
      const db = sqlOrOpts.database || defaultDatabase;
      if (db) payload.database = String(db);
      if (sqlOrOpts.format) payload.format = String(sqlOrOpts.format);
      if (sqlOrOpts.settings && typeof sqlOrOpts.settings === "object") {
        payload.settings = sqlOrOpts.settings;
      }
      return payload;
    }
    throw new TypeError("AnalyticsSQL requires a SQL string or options object");
  };

  return {
    async query(sqlOrOpts, params) {
      const payload = buildQueryPayload(sqlOrOpts, params);
      const result = await callRPC("query", payload);
      return {
        data: (result && Array.isArray(result.data) && result.data) || [],
        meta: (result && Array.isArray(result.meta) && result.meta) || [],
        rows: (result && typeof result.rows === "number" ? result.rows : 0),
        rows_before_limit_at_least:
          result && typeof result.rows_before_limit_at_least === "number"
            ? result.rows_before_limit_at_least
            : (result && typeof result.rows === "number" ? result.rows : 0),
        statistics: (result && result.statistics) || {},
        query_id: (result && result.query_id) || "",
      };
    },

    async exec(sqlOrOpts, params) {
      const payload = buildQueryPayload(sqlOrOpts, params);
      return callRPC("exec", payload);
    },

    async datasets(opts = {}) {
      const payload = {};
      const db = (opts && opts.database) || defaultDatabase;
      if (db) payload.database = String(db);
      return callRPC("datasets", payload);
    },
  };
}
`

type analyticsSQLBindingRenderer struct{}

func init() {
	RegisterNativeBinding(analyticsSQLBindingRenderer{})
}

func (analyticsSQLBindingRenderer) Key() string {
	return "analytics_sql"
}

func (analyticsSQLBindingRenderer) WranglerTypes() []string {
	return []string{"analytics_sql", "analytics"}
}

func (analyticsSQLBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfg, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: analytics_sql binding %q invalid config: %w", b.Name, err)
	}

	ctx.RegisterExtension(
		AnalyticsSQLBindingModule,
		AnalyticsSQLBindingFile,
		[]byte(AnalyticsSQLBindingShimJS),
	)

	database := b.DatabaseName
	if database == "" {
		if raw, ok := cfg["database"].(string); ok {
			database = raw
		}
	}
	dataset := b.Dataset
	if dataset == "" {
		if raw, ok := cfg["dataset"].(string); ok {
			dataset = raw
		}
	}

	meta := map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"bindingType": b.Type,
		"database":    database,
		"dataset":     dataset,
		"config":      cfg,
	}

	return ctx.RenderWrappedBinding(b.Name, AnalyticsSQLBindingModule, true, meta)
}
