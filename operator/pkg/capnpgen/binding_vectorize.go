package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// VectorizeBindingModule is the internal workerd extension module name for Cloudflare Vectorize.
	VectorizeBindingModule = "workerd-operator:vectorize-binding"
	// VectorizeBindingFile is the extension JS filename mounted under <BaseDir>/extensions/.
	VectorizeBindingFile = "vectorize-binding.js"
)

type vectorizeBindingRenderer struct{}

func init() {
	RegisterNativeBinding(vectorizeBindingRenderer{})
}

func (vectorizeBindingRenderer) Key() string {
	return "vectorize"
}

func (vectorizeBindingRenderer) WranglerTypes() []string {
	return []string{"vectorize"}
}

func (vectorizeBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: vectorize binding %q config: %w", b.Name, err)
	}

	indexName := strings.TrimSpace(b.IndexName)
	if indexName == "" {
		if raw, ok := cfgMap["index_name"].(string); ok && strings.TrimSpace(raw) != "" {
			indexName = strings.TrimSpace(raw)
		} else if raw, ok := cfgMap["indexName"].(string); ok && strings.TrimSpace(raw) != "" {
			indexName = strings.TrimSpace(raw)
		}
	}
	if indexName == "" {
		indexName = b.Name
	}

	ctx.RegisterExtension(VectorizeBindingModule, VectorizeBindingFile, []byte(VectorizeBindingShimJS))

	return ctx.RenderWrappedBinding(b.Name, VectorizeBindingModule, true, map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"indexName":   indexName,
		"config":      cfgMap,
	})
}

// VectorizeBindingShimJS implements the official Cloudflare Vectorize Client API
// (https://developers.cloudflare.com/vectorize/reference/client-api/) over Erlang RPC
// at POST /rpc/v1/native/vectorize/:op.
const VectorizeBindingShimJS = `// Internal extension module: "workerd-operator:vectorize-binding" (internal = true)
export default function createVectorizeBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const indexName = String((meta && (meta.indexName || meta.bindingName)) || "default");
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/vectorize/";

  const toNumberArray = (vec) => {
    if (Array.isArray(vec)) {
      return vec;
    }
    if (ArrayBuffer.isView(vec) || (vec && typeof vec[Symbol.iterator] === "function")) {
      return Array.from(vec);
    }
    return [];
  };

  const normalizeVectors = (vectors) => {
    if (!Array.isArray(vectors)) {
      throw new TypeError("Vectorize expects an array of vector objects");
    }
    return vectors.map((v) => {
      if (!v || typeof v !== "object") {
        throw new TypeError("Each vector must be an object with id and values");
      }
      const entry = {
        id: String(v.id),
        values: toNumberArray(v.values),
      };
      if (v.namespace !== undefined && v.namespace !== null && v.namespace !== "") {
        entry.namespace = String(v.namespace);
      }
      if (v.metadata && typeof v.metadata === "object") {
        entry.metadata = v.metadata;
      }
      return entry;
    });
  };

  const callOp = async (op, payload) => {
    const res = await rpc.fetch(baseUrl + op, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String((meta && meta.worker) || ""),
        "x-worker-namespace": String((meta && meta.namespace) || "default"),
        "x-binding-name": String((meta && meta.bindingName) || indexName),
      },
      body: JSON.stringify({
        index_name: indexName,
        ...(payload || {}),
      }),
    });

    let envelope = null;
    try {
      envelope = await res.json();
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const errObj = envelope && envelope.error ? envelope.error : {};
      const code = errObj.code || ("http_" + res.status);
      const msg = errObj.message || ("Vectorize." + op + " failed with HTTP " + res.status);
      const err = new Error(msg);
      err.code = code;
      err.status = res.status;
      throw err;
    }

    return envelope.result;
  };

  return {
    async insert(vectors) {
      return callOp("insert", { vectors: normalizeVectors(vectors) });
    },

    async upsert(vectors) {
      return callOp("upsert", { vectors: normalizeVectors(vectors) });
    },

    async query(vector, options = {}) {
      const opts = options && typeof options === "object" ? options : {};
      const payload = {
        vector: toNumberArray(vector),
      };
      if (opts.topK !== undefined) payload.topK = Number(opts.topK);
      if (opts.namespace !== undefined) payload.namespace = String(opts.namespace);
      if (opts.filter !== undefined) payload.filter = opts.filter;
      if (opts.returnValues !== undefined) payload.returnValues = Boolean(opts.returnValues);
      if (opts.returnMetadata !== undefined) payload.returnMetadata = opts.returnMetadata;
      return callOp("query", payload);
    },

    async queryById(vectorId, options = {}) {
      const opts = options && typeof options === "object" ? options : {};
      const payload = {
        id: String(vectorId),
      };
      if (opts.topK !== undefined) payload.topK = Number(opts.topK);
      if (opts.namespace !== undefined) payload.namespace = String(opts.namespace);
      if (opts.filter !== undefined) payload.filter = opts.filter;
      if (opts.returnValues !== undefined) payload.returnValues = Boolean(opts.returnValues);
      if (opts.returnMetadata !== undefined) payload.returnMetadata = opts.returnMetadata;
      return callOp("query_by_id", payload);
    },

    async getByIds(ids) {
      const list = Array.isArray(ids) ? ids.map(String) : [];
      const res = await callOp("get_by_ids", { ids: list });
      if (Array.isArray(res)) {
        return res;
      }
      return (res && Array.isArray(res.vectors)) ? res.vectors : [];
    },

    async deleteByIds(ids) {
      const list = Array.isArray(ids) ? ids.map(String) : [];
      return callOp("delete_by_ids", { ids: list });
    },

    async describe() {
      return callOp("describe", {});
    },

    async createMetadataIndex(propertyName, options = {}) {
      const opts = options && typeof options === "object" ? options : {};
      return callOp("create_metadata_index", {
        propertyName: String(propertyName),
        type: opts.type ? String(opts.type) : "string",
      });
    },

    async listMetadataIndexes() {
      const res = await callOp("list_metadata_indexes", {});
      if (Array.isArray(res)) {
        return res;
      }
      return (res && Array.isArray(res.metadataIndexes)) ? res.metadataIndexes : [];
    },

    async deleteMetadataIndex(propertyName) {
      return callOp("delete_metadata_index", {
        propertyName: String(propertyName),
      });
    },
  };
}
`
