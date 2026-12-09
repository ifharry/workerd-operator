// Internal extension module: "workerd-operator:d1-binding" (internal = true)
export default function createD1Binding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const db = encodeURIComponent(meta.databaseId || meta.databaseName || meta.bindingName);
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/d1/" + db;

  const post = async (endpoint, body) => {
    const res = await rpc.fetch(baseUrl + endpoint, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      throw new Error("D1(" + db + endpoint + ") HTTP " + res.status + ": " + (await res.text()));
    }
    const env = await res.json();
    if (env && env.ok === false) {
      throw new Error((env.error && env.error.message) || "D1 query error");
    }
    return env && "result" in env ? env.result : env;
  };

  class D1PreparedStatement {
    constructor(sql, params = []) {
      this._sql = sql;
      this._params = params;
    }
    bind(...values) {
      return new D1PreparedStatement(this._sql, values);
    }
    async all() {
      const res = await post("/query", { sql: this._sql, params: this._params });
      return {
        results: (res && res.results) || [],
        success: res && "success" in res ? Boolean(res.success) : true,
        meta: (res && res.meta) || {},
      };
    }
    async run() {
      return this.all();
    }
    async first(colName) {
      const { results } = await this.all();
      if (!results || results.length === 0) return null;
      const row = results[0];
      if (colName !== undefined) {
        return row && colName in row ? row[colName] : null;
      }
      return row;
    }
    async raw(options = {}) {
      const { results } = await this.all();
      if (!results || results.length === 0) return [];
      const cols = Object.keys(results[0]);
      const rows = results.map((r) => cols.map((c) => r[c]));
      if (options.columnNames) {
        return [cols, ...rows];
      }
      return rows;
    }
  }

  return {
    prepare(sql) {
      return new D1PreparedStatement(String(sql), []);
    },
    async batch(statements) {
      const payload = statements.map((s) => ({ sql: s._sql, params: s._params || [] }));
      const res = await post("/batch", { statements: payload });
      return Array.isArray(res) ? res : (res && res.results) || [];
    },
    async exec(sql) {
      return post("/exec", { sql: String(sql) });
    },
  };
}
