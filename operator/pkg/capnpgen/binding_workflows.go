package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// WorkflowsBindingKey is the canonical Helm feature-toggle key (bindings.workflows.enabled).
	WorkflowsBindingKey = "workflows"
	// WorkflowsBindingModule is the internal workerd extension module name for Cloudflare Workflows.
	WorkflowsBindingModule = "workerd-operator:workflows-binding"
	// WorkflowsBindingFile is the filename materialized under <BaseDir>/extensions/.
	WorkflowsBindingFile = "workflows-binding.js"
)

type workflowsBindingRenderer struct{}

func init() {
	RegisterNativeBinding(workflowsBindingRenderer{})
}

func (workflowsBindingRenderer) Key() string {
	return WorkflowsBindingKey
}

func (workflowsBindingRenderer) WranglerTypes() []string {
	return []string{"workflow"}
}

func (workflowsBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: workflow binding %q config: %w", b.Name, err)
	}

	workflowName := strings.TrimSpace(b.WorkflowName)
	if workflowName == "" {
		workflowName = pickStringConfig(cfgMap, "workflowName", "workflow_name", "name")
	}
	if workflowName == "" {
		workflowName = b.Name
	}

	className := strings.TrimSpace(b.ClassName)
	if className == "" {
		className = pickStringConfig(cfgMap, "className", "class_name")
	}
	if className == "" {
		className = workflowName
	}

	scriptName := strings.TrimSpace(b.ScriptName)
	if scriptName == "" {
		scriptName = pickStringConfig(cfgMap, "scriptName", "script_name")
	}
	if scriptName == "" {
		scriptName = ctx.WorkerName()
	}

	targetURL := pickStringConfig(cfgMap, "targetUrl", "target_url")

	ctx.RegisterExtension(WorkflowsBindingModule, WorkflowsBindingFile, []byte(WorkflowsBindingShimJS))

	meta := map[string]any{
		"worker":       ctx.WorkerName(),
		"namespace":    ctx.WorkerNamespace(),
		"bindingName":  b.Name,
		"workflowName": workflowName,
		"className":    className,
		"scriptName":   scriptName,
	}
	if targetURL != "" {
		meta["targetUrl"] = targetURL
	}

	return ctx.RenderWrappedBinding(b.Name, WorkflowsBindingModule, true, meta)
}

func pickStringConfig(cfg map[string]any, keys ...string) string {
	for _, k := range keys {
		if raw, ok := cfg[k]; ok {
			if s, ok := raw.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

// WorkflowsBindingShimJS is the internal ES module ("workerd-operator:workflows-binding", internal = true)
// implementing the official Cloudflare Workers Workflows API:
//   - env.WORKFLOW.create({ id?, params?, retention? }) -> WorkflowInstance
//   - env.WORKFLOW.createBatch(items) -> WorkflowInstance[]
//   - env.WORKFLOW.get(id) -> WorkflowInstance
//   - WorkflowInstance: { id, status(), pause(), resume(), terminate(), restart(), sendEvent({ type, payload }) }
//   - Durable WorkflowStep checkpointing: step.do(name, config?, fn), step.sleep(name, duration),
//     step.sleepUntil(name, timestamp), step.waitForEvent(name, { type, timeout? })
//   - WorkflowEntrypoint & NonRetryableError helpers
const WorkflowsBindingShimJS = `// Internal extension module: "workerd-operator:workflows-binding" (internal = true)

export class NonRetryableError extends Error {
  constructor(message, name) {
    super(String(message || "Non-retryable workflow error"));
    this.name = name || "NonRetryableError";
    this.nonRetryable = true;
  }
}

export class WorkflowWaitError extends Error {
  constructor(message, details = {}) {
    super(String(message || "Workflow waiting"));
    this.name = "WorkflowWaitError";
    this.code = "workflow_waiting";
    this.details = details;
  }
}

export class WorkflowEntrypoint {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }
  async run(_event, _step) {
    throw new Error("WorkflowEntrypoint.run(event, step) must be implemented by subclass");
  }
}

const DURATION_UNITS_MS = {
  "": 1,
  ms: 1,
  millisecond: 1,
  milliseconds: 1,
  s: 1000,
  sec: 1000,
  secs: 1000,
  second: 1000,
  seconds: 1000,
  m: 60000,
  min: 60000,
  mins: 60000,
  minute: 60000,
  minutes: 60000,
  h: 3600000,
  hr: 3600000,
  hrs: 3600000,
  hour: 3600000,
  hours: 3600000,
  d: 86400000,
  day: 86400000,
  days: 86400000,
  w: 604800000,
  week: 604800000,
  weeks: 604800000,
};

export function parseDurationMs(duration) {
  if (typeof duration === "number" && Number.isFinite(duration) && duration >= 0) {
    return Math.trunc(duration);
  }
  if (typeof duration === "string") {
    const trimmed = duration.trim().toLowerCase();
    const match = /^([0-9]+(?:\.[0-9]+)?)\s*([a-z]*)$/.exec(trimmed);
    if (match) {
      const value = Number(match[1]);
      const mult = DURATION_UNITS_MS[match[2]];
      if (Number.isFinite(value) && mult !== undefined) {
        return Math.trunc(value * mult);
      }
    }
  }
  throw new Error("Workflows: invalid duration '" + String(duration) + "'");
}

function sleepLocal(ms) {
  if (!ms || ms <= 0) return Promise.resolve();
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function computeRetryDelayMs(retries, attempt) {
  const base = retries && retries.delay !== undefined ? parseDurationMs(retries.delay) : 100;
  const backoff = (retries && retries.backoff) || "constant";
  if (backoff === "linear") {
    return base * attempt;
  }
  if (backoff === "exponential") {
    return base * Math.pow(2, Math.max(0, attempt - 1));
  }
  return base;
}

export default function createWorkflowBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const workflowName = meta.workflowName || meta.bindingName || "default";
  const className = meta.className || workflowName;
  const scriptName = meta.scriptName || meta.worker || "";
  const namespace = meta.namespace || "default";
  const targetUrl = meta.targetUrl || "";

  const rpcBase = "http://erlang-rpc.internal/rpc/v1/native/workflows/";

  const callRpc = async (op, payload = {}) => {
    const body = {
      workflow: workflowName,
      class_name: className,
      script_name: scriptName,
      namespace,
      worker: meta.worker || scriptName,
      ...payload,
    };
    if (targetUrl && !body.target_url) {
      body.target_url = targetUrl;
    }

    const res = await rpc.fetch(rpcBase + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-binding-name": String(meta.bindingName || ""),
      },
      body: JSON.stringify(body),
    });

    let envelope = null;
    const rawText = await res.text();
    try {
      envelope = rawText ? JSON.parse(rawText) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const errObj = (envelope && envelope.error) || {};
      const msg = errObj.message || rawText || ("Workflows." + op + " failed with HTTP " + res.status);
      const err = new Error(msg);
      err.status = res.status;
      if (errObj.code) {
        err.code = errObj.code;
      }
      throw err;
    }
    return envelope.result;
  };

  const formatStatus = (raw, fallbackId) => {
    const out = {
      id: (raw && raw.id) || String(fallbackId),
      workflow: (raw && raw.workflow) || workflowName,
      status: (raw && raw.status) || "queued",
      steps: (raw && raw.steps) || [],
    };
    if (raw && raw.error !== undefined && raw.error !== null) {
      out.error = raw.error;
    }
    if (raw && raw.output !== undefined && raw.output !== null) {
      out.output = raw.output;
    }
    if (raw && raw.created_at) {
      out.createdAt = raw.created_at;
    }
    if (raw && raw.updated_at) {
      out.updatedAt = raw.updated_at;
    }
    return out;
  };

  const makeInstance = (instanceId) => {
    const idStr = String(instanceId);
    return {
      id: idStr,
      async status() {
        const res = await callRpc("status", { id: idStr });
        return formatStatus(res, idStr);
      },
      async pause() {
        await callRpc("pause", { id: idStr });
      },
      async resume() {
        await callRpc("resume", { id: idStr });
      },
      async terminate() {
        await callRpc("terminate", { id: idStr });
      },
      async restart() {
        await callRpc("restart", { id: idStr });
      },
      async sendEvent(event = {}) {
        if (!event || !event.type) {
          throw new Error("WorkflowInstance.sendEvent requires { type, payload? }");
        }
        await callRpc("send_event", {
          id: idStr,
          type: String(event.type),
          payload: event.payload !== undefined ? event.payload : null,
        });
      },
    };
  };

  const createStepContext = (instanceId, stepOpts = {}) => {
    const idStr = String(instanceId);
    const maxInlineSleepMs =
      typeof stepOpts.maxInlineSleepMs === "number" ? stepOpts.maxInlineSleepMs : 5000;

    return {
      async do(name, configOrFn, maybeFn) {
        if (!name || typeof name !== "string") {
          throw new Error("step.do requires a non-empty step name");
        }
        let config = {};
        let fn = configOrFn;
        if (typeof configOrFn !== "function") {
          config = configOrFn || {};
          fn = maybeFn;
        }
        if (typeof fn !== "function") {
          throw new Error("step.do('" + name + "') requires a callback function");
        }

        const existing = await callRpc("step_get", { id: idStr, step: name });
        if (existing && existing.found && existing.step && existing.step.status === "completed") {
          return existing.step.result;
        }

        const retries = config.retries || {};
        const maxRetries =
          typeof retries.limit === "number" && retries.limit >= 0 ? Math.trunc(retries.limit) : 0;

        let attempt = 0;
        let lastErr = null;
        while (attempt <= maxRetries) {
          attempt += 1;
          try {
            const result = await fn();
            await callRpc("step_put", {
              id: idStr,
              step: name,
              kind: "do",
              status: "completed",
              result: result !== undefined ? result : null,
              attempts: attempt,
            });
            return result;
          } catch (err) {
            lastErr = err;
            const isNonRetryable =
              err instanceof NonRetryableError ||
              Boolean(err && (err.nonRetryable === true || err.name === "NonRetryableError"));
            if (isNonRetryable || attempt > maxRetries) {
              break;
            }
            const delayMs = computeRetryDelayMs(retries, attempt);
            if (delayMs > 0) {
              await sleepLocal(delayMs);
            }
          }
        }

        await callRpc("step_put", {
          id: idStr,
          step: name,
          kind: "do",
          status: "failed",
          error: {
            name: (lastErr && lastErr.name) || "Error",
            message: (lastErr && lastErr.message) || String(lastErr),
          },
          attempts: attempt,
        });
        throw lastErr;
      },

      async sleep(name, duration) {
        if (!name || typeof name !== "string") {
          throw new Error("step.sleep requires a non-empty step name");
        }
        const durationMs = parseDurationMs(duration);
        const res = await callRpc("step_sleep", {
          id: idStr,
          step: name,
          kind: "sleep",
          duration_ms: durationMs,
        });
        if (res && res.completed) {
          return;
        }
        const remainingMs = (res && res.sleep_ms) || durationMs;
        if (stepOpts.awaitShortSleep !== false && remainingMs <= maxInlineSleepMs) {
          await sleepLocal(remainingMs + 10);
          await callRpc("step_sleep", {
            id: idStr,
            step: name,
            kind: "sleep",
            duration_ms: 0,
          });
          return;
        }
        throw new WorkflowWaitError("Workflow sleeping at step '" + name + "'", {
          step: name,
          wakeAtMs: res && res.wake_at_ms,
        });
      },

      async sleepUntil(name, timestamp) {
        if (!name || typeof name !== "string") {
          throw new Error("step.sleepUntil requires a non-empty step name");
        }
        const wakeAtMs =
          timestamp instanceof Date
            ? timestamp.getTime()
            : typeof timestamp === "number"
              ? Math.trunc(timestamp)
              : Date.parse(String(timestamp));
        if (!Number.isFinite(wakeAtMs)) {
          throw new Error("step.sleepUntil('" + name + "') received invalid timestamp");
        }
        const res = await callRpc("step_sleep", {
          id: idStr,
          step: name,
          kind: "sleepUntil",
          wake_at_ms: wakeAtMs,
        });
        if (res && res.completed) {
          return;
        }
        const remainingMs = Math.max(0, wakeAtMs - Date.now());
        if (stepOpts.awaitShortSleep !== false && remainingMs <= maxInlineSleepMs) {
          await sleepLocal(remainingMs + 10);
          await callRpc("step_sleep", {
            id: idStr,
            step: name,
            kind: "sleepUntil",
            wake_at_ms: wakeAtMs,
          });
          return;
        }
        throw new WorkflowWaitError("Workflow sleeping until timestamp at step '" + name + "'", {
          step: name,
          wakeAtMs,
        });
      },

      async waitForEvent(name, options = {}) {
        if (!name || typeof name !== "string") {
          throw new Error("step.waitForEvent requires a non-empty step name");
        }
        if (!options || !options.type) {
          throw new Error("step.waitForEvent('" + name + "') requires { type, timeout? }");
        }
        const payload = {
          id: idStr,
          step: name,
          type: String(options.type),
        };
        if (options.timeout !== undefined) {
          payload.timeout_ms = parseDurationMs(options.timeout);
        }
        const res = await callRpc("step_wait_for_event", payload);
        if (res && res.found && res.event) {
          return {
            type: res.event.type,
            payload: res.event.payload,
            timestamp: res.event.timestamp ? new Date(res.event.timestamp) : new Date(),
          };
        }
        throw new WorkflowWaitError(
          "Workflow waiting for event '" + String(options.type) + "' at step '" + name + "'",
          { step: name, eventType: String(options.type) }
        );
      },
    };
  };

  return {
    async create(options = {}) {
      const payload = {};
      if (options && options.id !== undefined) {
        payload.id = String(options.id);
      }
      if (options && options.params !== undefined) {
        payload.params = options.params;
      }
      if (options && options.retention !== undefined) {
        payload.retention = options.retention;
      }
      if (options && options.dispatch === false) {
        payload.dispatch = false;
      }
      const res = await callRpc("create", payload);
      return makeInstance(res.id);
    },

    async createBatch(batch = []) {
      if (!Array.isArray(batch)) {
        throw new Error("Workflow.createBatch expects an array of creation options");
      }
      const items = batch.map((item) => {
        const entry = {};
        if (item && item.id !== undefined) entry.id = String(item.id);
        if (item && item.params !== undefined) entry.params = item.params;
        if (item && item.retention !== undefined) entry.retention = item.retention;
        return entry;
      });
      const res = await callRpc("create_batch", { batch: items });
      const created = (res && res.instances) || [];
      return created.map((inst) => makeInstance(inst.id));
    },

    async get(id) {
      if (id === undefined || id === null || String(id).trim() === "") {
        throw new Error("Workflow.get requires a non-empty instance id");
      }
      const res = await callRpc("get", { id: String(id) });
      return makeInstance((res && res.id) || String(id));
    },

    createStepContext,

    async runInstance(instanceId, entrypointOrFn, event = {}) {
      const idStr = String(instanceId);
      const step = createStepContext(idStr);
      const wfEvent = {
        payload: event && event.payload !== undefined ? event.payload : {},
        timestamp: event && event.timestamp ? new Date(event.timestamp) : new Date(),
        instanceId: idStr,
      };
      try {
        const output =
          typeof entrypointOrFn === "function"
            ? await entrypointOrFn(wfEvent, step)
            : await entrypointOrFn.run(wfEvent, step);
        await callRpc("complete", {
          id: idStr,
          output: output !== undefined ? output : null,
        });
        return { status: "complete", output };
      } catch (err) {
        if (err instanceof WorkflowWaitError || (err && err.code === "workflow_waiting")) {
          return { status: "waiting", details: err.details || {} };
        }
        await callRpc("fail", {
          id: idStr,
          error: {
            name: (err && err.name) || "Error",
            message: (err && err.message) || String(err),
          },
        });
        throw err;
      }
    },

    NonRetryableError,
    WorkflowWaitError,
    WorkflowEntrypoint,
  };
}
`
