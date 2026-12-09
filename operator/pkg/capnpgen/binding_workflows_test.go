package capnpgen

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestWorkflowsBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("workflow")
	if !ok {
		t.Fatal("expected init() to register 'workflow' binding type")
	}
	if plugin.Key() != WorkflowsBindingKey {
		t.Fatalf("expected Key()=%q, got %q", WorkflowsBindingKey, plugin.Key())
	}
	if _, ok := LookupNativeBindingByKey("workflows"); !ok {
		t.Fatal("expected LookupNativeBindingByKey('workflows') to succeed")
	}
	if got := CanonicalBindingKey("workflow"); got != "workflows" {
		t.Fatalf("expected CanonicalBindingKey('workflow')='workflows', got %q", got)
	}
}

func TestWorkflowsBindingDisabledError(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "wf-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "wf-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:         "MY_WORKFLOW",
					Type:         "workflow",
					WorkflowName: "order-pipeline",
					ClassName:    "OrderPipeline",
				},
			},
		},
	}

	t.Run("env var BINDING_WORKFLOWS_ENABLED=false", func(t *testing.T) {
		t.Setenv("BINDING_WORKFLOWS_ENABLED", "false")
		if BindingEnabled("workflows") {
			t.Fatal("expected BindingEnabled('workflows') == false")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
		if disabledErr.Key != "workflows" || disabledErr.BindingName != "MY_WORKFLOW" || disabledErr.BindingType != "workflow" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("BINDINGS_CONFIG_JSON disables workflows", func(t *testing.T) {
		t.Setenv("BINDING_WORKFLOWS_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"workflows":{"enabled":false}}`)
		if BindingEnabled("workflows") {
			t.Fatal("expected BindingEnabled('workflows') == false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if _, ok := IsBindingDisabledError(err); !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
	})

	t.Run("RenderInput.BindingToggles disables workflows", func(t *testing.T) {
		t.Setenv("BINDING_WORKFLOWS_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", "")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"workflows": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if _, ok := IsBindingDisabledError(err); !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
	})
}

func TestWorkflowsBindingRenderCapnpAndShim(t *testing.T) {
	t.Setenv("BINDING_WORKFLOWS_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	rawCfg, err := json.Marshal(map[string]any{
		"targetUrl": "http://worker-orders.prod.svc.cluster.local:8080",
	})
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "orders-api", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "orders-api",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:         "ORDER_WORKFLOW",
					Type:         "workflow",
					WorkflowName: "order-pipeline",
					ClassName:    "OrderPipeline",
					ScriptName:   "orders-worker",
					Config:       &apiextensionsv1.JSON{Raw: rawCfg},
				},
				{
					// Fallback defaults when optional fields are omitted
					Name: "DEFAULT_WF",
					Type: "workflow",
				},
			},
		},
	}

	// Missing RPCHTTPAddress must error
	if _, err := Generate(RenderInput{
		Worker:  worker,
		Modules: baseModules,
	}); err == nil {
		t.Fatal("expected error when RPCHTTPAddress is omitted for workflow binding")
	}

	out, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        baseModules,
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "wf-rpc-secret",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	expectedSnippets := []string{
		`name = "erlang-rpc"`,
		`X-Workerd-Operator-Token`,
		`wf-rpc-secret`,
		`name = "workerd-operator:workflows-binding"`,
		`esModule = embed "extensions/workflows-binding.js"`,
		`internal = true`,
		`name = "ORDER_WORKFLOW"`,
		`moduleName = "workerd-operator:workflows-binding"`,
		`\"workflowName\":\"order-pipeline\"`,
		`\"className\":\"OrderPipeline\"`,
		`\"scriptName\":\"orders-worker\"`,
		`\"targetUrl\":\"http://worker-orders.prod.svc.cluster.local:8080\"`,
		`name = "DEFAULT_WF"`,
		`\"workflowName\":\"DEFAULT_WF\"`,
		`\"scriptName\":\"orders-api\"`,
	}
	for _, want := range expectedSnippets {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n---\n%s", want, out.ConfigCapnp)
		}
	}

	shimBytes, ok := out.Extensions[WorkflowsBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q in RenderOutput.Extensions", WorkflowsBindingFile)
	}
	shim := string(shimBytes)
	for _, apiSym := range []string{
		"async create(",
		"async createBatch(",
		"async get(",
		"async status(",
		"async pause(",
		"async resume(",
		"async terminate(",
		"async restart(",
		"async sendEvent(",
		"async do(",
		"async sleep(",
		"async sleepUntil(",
		"async waitForEvent(",
		"WorkflowEntrypoint",
		"NonRetryableError",
		"/rpc/v1/native/workflows/",
	} {
		if !strings.Contains(shim, apiSym) {
			t.Errorf("expected workflows JS shim to contain %q", apiSym)
		}
	}

	// Deterministic hashing across identical renders
	out2, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        baseModules,
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "wf-rpc-secret",
	})
	if err != nil {
		t.Fatalf("second Generate failed: %v", err)
	}
	if out.ConfigHash != out2.ConfigHash {
		t.Fatalf("non-deterministic ConfigHash: %q vs %q", out.ConfigHash, out2.ConfigHash)
	}
}

func TestWorkflowsBindingShimRuntimeExecution(t *testing.T) {
	nodePath, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not available in PATH; skipping JS runtime shim execution test")
	}

	tmpDir := t.TempDir()
	shimPath := filepath.Join(tmpDir, "workflows-binding.mjs")
	if err := os.WriteFile(shimPath, []byte(WorkflowsBindingShimJS), 0o600); err != nil {
		t.Fatalf("write shim: %v", err)
	}

	harness := `
import assert from "node:assert/strict";
import createWorkflowBinding, { NonRetryableError, WorkflowEntrypoint, parseDurationMs } from "./workflows-binding.mjs";

assert.equal(parseDurationMs("5 seconds"), 5000);
assert.equal(parseDurationMs("2 minutes"), 120000);
assert.equal(parseDurationMs(250), 250);

// In-memory mock of Erlang RPC /rpc/v1/native/workflows/:op
const instances = new Map();
const steps = new Map();
const events = new Map();

const rpc = {
  async fetch(url, init) {
    const op = decodeURIComponent(url.split("/").pop());
    const body = JSON.parse(init.body);
    const key = body.workflow + ":" + body.id;

    const ok = (result) => new Response(JSON.stringify({ ok: true, result }), { status: 200 });
    const fail = (status, code, message) =>
      new Response(JSON.stringify({ ok: false, error: { code, message } }), { status });

    if (op === "create") {
      const id = body.id || "auto-1";
      const k = body.workflow + ":" + id;
      if (instances.has(k)) return fail(400, "instance_already_exists", "exists");
      const inst = { id, workflow: body.workflow, status: "queued", params: body.params || {}, output: null, error: null };
      instances.set(k, inst);
      events.set(k, []);
      return ok(inst);
    }
    if (op === "create_batch") {
      const created = body.batch.map((it, i) => {
        const id = it.id || ("batch-" + i);
        const inst = { id, workflow: body.workflow, status: "queued", params: it.params || {}, output: null, error: null };
        instances.set(body.workflow + ":" + id, inst);
        events.set(body.workflow + ":" + id, []);
        return inst;
      });
      return ok({ instances: created, count: created.length });
    }
    if (op === "get" || op === "status") {
      const inst = instances.get(key);
      if (!inst) return fail(404, "not_found", "not found");
      return ok({ ...inst, steps: [...steps.entries()].filter(([k]) => k.startsWith(key + ":")).map(([, v]) => v) });
    }
    if (op === "pause") {
      instances.get(key).status = "paused";
      return ok(instances.get(key));
    }
    if (op === "resume") {
      instances.get(key).status = "running";
      return ok(instances.get(key));
    }
    if (op === "terminate") {
      instances.get(key).status = "terminated";
      return ok(instances.get(key));
    }
    if (op === "restart") {
      const inst = instances.get(key);
      inst.status = "queued";
      inst.output = null;
      return ok(inst);
    }
    if (op === "send_event") {
      const list = events.get(key) || [];
      list.push({ type: body.type, payload: body.payload, timestamp: new Date().toISOString() });
      events.set(key, list);
      return ok({ ok: true, delivered: true });
    }
    if (op === "step_get") {
      const s = steps.get(key + ":" + body.step);
      return ok(s ? { found: true, step: s } : { found: false, step: null });
    }
    if (op === "step_put") {
      const s = { name: body.step, kind: body.kind, status: body.status, result: body.result, attempts: body.attempts };
      steps.set(key + ":" + body.step, s);
      return ok({ ok: true, step: s });
    }
    if (op === "step_sleep") {
      const s = { name: body.step, kind: body.kind, status: "completed", result: null };
      steps.set(key + ":" + body.step, s);
      return ok({ completed: true, sleep_ms: 0, step: s });
    }
    if (op === "step_wait_for_event") {
      const list = events.get(key) || [];
      const idx = list.findIndex((e) => e.type === body.type);
      if (idx === -1) return ok({ found: false, status: "waiting" });
      const [ev] = list.splice(idx, 1);
      steps.set(key + ":" + body.step, { name: body.step, kind: "waitForEvent", status: "completed", result: ev });
      return ok({ found: true, event: ev });
    }
    if (op === "complete") {
      const inst = instances.get(key);
      inst.status = "complete";
      inst.output = body.output;
      return ok(inst);
    }
    if (op === "fail") {
      const inst = instances.get(key);
      inst.status = "errored";
      inst.error = body.error;
      return ok(inst);
    }
    return fail(400, "unknown_op", op);
  },
};

const wf = createWorkflowBinding({
  rpc,
  meta: { worker: "orders-api", namespace: "prod", bindingName: "WORKFLOW", workflowName: "orders", className: "OrdersWF" },
});

// 1. create, get, status, pause, resume, sendEvent, terminate, restart
const inst = await wf.create({ id: "run-1", params: { total: 42 } });
assert.equal(inst.id, "run-1");
assert.equal((await inst.status()).status, "queued");
await inst.pause();
assert.equal((await inst.status()).status, "paused");
await inst.resume();
assert.equal((await inst.status()).status, "running");
await inst.sendEvent({ type: "approved", payload: { by: "alice" } });

const fetched = await wf.get("run-1");
assert.equal(fetched.id, "run-1");

// 2. createBatch
const batch = await wf.createBatch([{ id: "b-1", params: { n: 1 } }, { id: "b-2", params: { n: 2 } }]);
assert.equal(batch.length, 2);
assert.equal(batch[0].id, "b-1");
assert.equal(batch[1].id, "b-2");

// 3. Durable step.do memoization + retries + step.sleep + step.waitForEvent via WorkflowEntrypoint
let execCount = 0;
let flakyAttempts = 0;
class MyOrderWorkflow extends WorkflowEntrypoint {
  async run(event, step) {
    const val = await step.do("compute", async () => {
      execCount += 1;
      return { doubled: event.payload.total * 2 };
    });
    const retryRes = await step.do("flaky-call", { retries: { limit: 2, delay: "5 ms", backoff: "linear" } }, async () => {
      flakyAttempts += 1;
      if (flakyAttempts < 2) throw new Error("transient");
      return "recovered";
    });
    await step.sleep("short-pause", "10 ms");
    await step.sleepUntil("past-ts", Date.now() - 1000);
    const ev = await step.waitForEvent("wait-approval", { type: "approved" });
    return { val, retryRes, approvedBy: ev.payload.by };
  }
}

const ep = new MyOrderWorkflow({}, {});
const run1 = await wf.runInstance("run-1", ep, { payload: { total: 21 } });
assert.equal(run1.status, "complete");
assert.deepEqual(run1.output, { val: { doubled: 42 }, retryRes: "recovered", approvedBy: "alice" });
assert.equal(execCount, 1);
assert.equal(flakyAttempts, 2);

// Re-running step.do("compute") returns memoized result without executing callback again!
const stepCtx = wf.createStepContext("run-1");
const cached = await stepCtx.do("compute", async () => {
  execCount += 1;
  return { doubled: 999 };
});
assert.deepEqual(cached, { doubled: 42 });
assert.equal(execCount, 1);

// NonRetryableError stops immediately on attempt 1
let nonRetryCalls = 0;
await assert.rejects(
  () => stepCtx.do("non-retryable", { retries: { limit: 5, delay: 1 } }, async () => {
    nonRetryCalls += 1;
    throw new NonRetryableError("fatal");
  }),
  /fatal/
);
assert.equal(nonRetryCalls, 1);

// terminate & restart
await batch[0].terminate();
assert.equal((await batch[0].status()).status, "terminated");
await batch[0].restart();
assert.equal((await batch[0].status()).status, "queued");
`

	harnessPath := filepath.Join(tmpDir, "test.mjs")
	if err := os.WriteFile(harnessPath, []byte(harness), 0o600); err != nil {
		t.Fatalf("write harness: %v", err)
	}

	cmd := exec.Command(nodePath, harnessPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("JS workflows shim execution failed: %v\noutput:\n%s", err, string(out))
	}
}
