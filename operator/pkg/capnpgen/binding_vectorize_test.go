package capnpgen

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestVectorizeBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("vectorize")
	if !ok {
		t.Fatal("expected vectorize plugin to be auto-registered via init()")
	}
	if plugin.Key() != "vectorize" {
		t.Fatalf("expected plugin key %q, got %q", "vectorize", plugin.Key())
	}
	byKey, ok := LookupNativeBindingByKey("vectorize")
	if !ok || byKey.Key() != "vectorize" {
		t.Fatalf("expected LookupNativeBindingByKey(vectorize) to succeed")
	}
	if got := CanonicalBindingKey("vectorize"); got != "vectorize" {
		t.Fatalf("expected CanonicalBindingKey(vectorize) = %q, got %q", "vectorize", got)
	}
}

func TestVectorizeBindingRenderAndShim(t *testing.T) {
	t.Setenv("BINDING_VECTORIZE_ENABLED", "true")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "semantic-search", Namespace: "ai-prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "semantic-search",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:      "PROD_SEARCH",
					Type:      "vectorize",
					IndexName: "production-doc-search",
				},
				{
					Name:   "CFG_INDEX",
					Type:   "vectorize",
					Config: &apiextensionsv1.JSON{Raw: []byte(`{"index_name":"cfg-fallback-index"}`)},
				},
				{
					Name: "DEFAULT_IDX",
					Type: "vectorize",
				},
			},
		},
	}

	in := RenderInput{
		Worker: worker,
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(req, env) { return Response.json(await env.PROD_SEARCH.describe()); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc.ai-prod.svc:8081",
		RPCAuthToken:   "rpc-secret",
	}

	out1, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}
	out2, err := Generate(in)
	if err != nil {
		t.Fatalf("second Generate failed: %v", err)
	}
	if out1.ConfigHash != out2.ConfigHash || out1.ConfigCapnp != out2.ConfigCapnp {
		t.Fatal("expected deterministic config.capnp output and ConfigHash")
	}

	capnpChecks := []string{
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.ai-prod.svc:8081"`,
		`name = "workerd-operator:vectorize-binding"`,
		`esModule = embed "extensions/vectorize-binding.js"`,
		`internal = true`,
		`name = "PROD_SEARCH"`,
		`moduleName = "workerd-operator:vectorize-binding"`,
		`\"indexName\":\"production-doc-search\"`,
		`\"indexName\":\"cfg-fallback-index\"`,
		`\"indexName\":\"DEFAULT_IDX\"`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[VectorizeBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q in RenderOutput.Extensions", VectorizeBindingFile)
	}
	shim := string(shimBytes)
	shimChecks := []string{
		"http://erlang-rpc.internal/rpc/v1/native/vectorize/",
		"async insert(vectors)",
		"async upsert(vectors)",
		"async query(vector, options = {})",
		"async queryById(vectorId, options = {})",
		"async getByIds(ids)",
		"async deleteByIds(ids)",
		"async describe()",
		"async createMetadataIndex(propertyName, options = {})",
		"async listMetadataIndexes()",
		"async deleteMetadataIndex(propertyName)",
		"ArrayBuffer.isView",
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected vectorize JS shim to contain %q", want)
		}
	}
}

func TestVectorizeBindingDisabledReturnsBindingDisabledError(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "vec-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Bindings: []v1alpha1.BindingSpec{
				{Name: "VECTORIZE", Type: "vectorize", IndexName: "docs"},
			},
		},
	}

	t.Run("disabled via BINDING_VECTORIZE_ENABLED", func(t *testing.T) {
		t.Setenv("BINDING_VECTORIZE_ENABLED", "false")
		if BindingEnabled("vectorize") {
			t.Fatal("expected BindingEnabled(\"vectorize\") == false")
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
		if disabledErr.Key != "vectorize" || disabledErr.BindingName != "VECTORIZE" || disabledErr.BindingType != "vectorize" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("disabled via BINDINGS_CONFIG_JSON", func(t *testing.T) {
		t.Setenv("BINDING_VECTORIZE_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"vectorize":{"enabled":false}}`)
		if BindingEnabled("vectorize") {
			t.Fatal("expected BindingEnabled(\"vectorize\") == false via BINDINGS_CONFIG_JSON")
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

	t.Run("disabled via RenderInput.BindingToggles", func(t *testing.T) {
		t.Setenv("BINDING_VECTORIZE_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"vectorize": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if _, ok := IsBindingDisabledError(err); !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
	})
}

func TestVectorizeBindingRequiresRPCHTTPAddress(t *testing.T) {
	t.Setenv("BINDING_VECTORIZE_ENABLED", "true")
	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "vec-no-rpc", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "VECTORIZE", Type: "vectorize", IndexName: "docs"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
	})
	if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected error mentioning RPCHTTPAddress, got: %v", err)
	}
}

func TestVectorizeBindingRealWorkerdRuntime(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd Vectorize runtime test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}
	t.Setenv("BINDING_VECTORIZE_ENABLED", "true")

	var (
		mu       sync.Mutex
		recorded []string
	)
	rpcServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		mu.Lock()
		recorded = append(recorded, r.URL.Path)
		mu.Unlock()

		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/rpc/v1/native/vectorize/insert":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"mutationId": "m-ins", "ids": []string{"doc-1"}, "count": 1},
			})
		case "/rpc/v1/native/vectorize/upsert":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"mutationId": "m-up", "ids": []string{"doc-1"}, "count": 1},
			})
		case "/rpc/v1/native/vectorize/query":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"count": 1,
					"matches": []map[string]any{
						{"id": "doc-1", "score": 0.99, "metadata": map[string]any{"category": "docs"}},
					},
				},
			})
		case "/rpc/v1/native/vectorize/get_by_ids":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"vectors": []map[string]any{
						{"id": "doc-1", "values": []float64{1, 0, 0}},
					},
				},
			})
		case "/rpc/v1/native/vectorize/delete_by_ids":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"mutationId": "m-del", "ids": []string{"doc-1"}, "count": 1},
			})
		case "/rpc/v1/native/vectorize/describe":
			if payload["index_name"] == "unconfigured-idx" {
				w.WriteHeader(http.StatusPreconditionFailed)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"ok":    false,
					"error": map[string]any{"code": "downstream_not_configured", "message": "Set BINDING_VECTORIZE_ENDPOINT"},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"name": payload["index_name"], "dimensions": 3, "vectorCount": 1},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":    false,
				"error": map[string]any{"code": "not_found", "message": r.URL.Path},
			})
		}
	}))
	defer rpcServer.Close()

	httpPort := vectorizeFreePort(t)
	healthPort := vectorizeFreePort(t)
	rpcAddr := strings.TrimPrefix(rpcServer.URL, "http://")

	workerJS := `export default {
  async fetch(req, env) {
    const ins = await env.VECTORIZE.insert([
      { id: "doc-1", values: new Float32Array([1, 0, 0]), namespace: "prod", metadata: { category: "docs" } }
    ]);
    const up = await env.VECTORIZE.upsert([
      { id: "doc-1", values: [1, 0, 0] }
    ]);
    const q = await env.VECTORIZE.query(new Float32Array([1, 0, 0]), {
      topK: 3,
      namespace: "prod",
      filter: { category: "docs" },
      returnValues: true,
      returnMetadata: "all"
    });
    const got = await env.VECTORIZE.getByIds(["doc-1"]);
    const desc = await env.VECTORIZE.describe();
    const del = await env.VECTORIZE.deleteByIds(["doc-1"]);
    let unconfCode = "";
    try {
      await env.UNCONFIGURED.describe();
    } catch (err) {
      unconfCode = err.code || "";
    }
    return Response.json({ ins, up, q, got, desc, del, unconfCode });
  }
};`

	modules := []ModuleFile{
		{Name: "index.js", SafeKey: "index.js", Type: "esm", Data: []byte(workerJS)},
	}
	rendered, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "vec-runtime-test", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				ScriptName: "vec-runtime-test",
				MainModule: "index.js",
				Bindings: []v1alpha1.BindingSpec{
					{Name: "VECTORIZE", Type: "vectorize", IndexName: "prod-docs"},
					{Name: "UNCONFIGURED", Type: "vectorize", IndexName: "unconfigured-idx"},
				},
			},
		},
		Modules:        modules,
		RPCHTTPAddress: rpcAddr,
		HTTPAddress:    fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:  fmt.Sprintf("127.0.0.1:%d", healthPort),
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	tmpDir := t.TempDir()
	extDir := filepath.Join(tmpDir, "extensions")
	modDir := filepath.Join(tmpDir, "modules")
	if err := os.MkdirAll(extDir, 0o755); err != nil {
		t.Fatalf("mkdir extensions: %v", err)
	}
	if err := os.MkdirAll(modDir, 0o755); err != nil {
		t.Fatalf("mkdir modules: %v", err)
	}
	if err := os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(rendered.ConfigCapnp), 0o644); err != nil {
		t.Fatalf("write config.capnp: %v", err)
	}
	for name, data := range rendered.Extensions {
		if err := os.WriteFile(filepath.Join(extDir, name), data, 0o644); err != nil {
			t.Fatalf("write extension %s: %v", name, err)
		}
	}
	for _, m := range modules {
		if err := os.WriteFile(filepath.Join(modDir, m.SafeKey), m.Data, 0o644); err != nil {
			t.Fatalf("write module %s: %v", m.SafeKey, err)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	containerName := fmt.Sprintf("workerd-vectorize-test-%d", time.Now().UnixNano())
	var logs bytes.Buffer
	cmd := exec.CommandContext(ctx,
		"docker", "run", "--rm",
		"--name", containerName,
		"--network", "host",
		"-v", tmpDir+":/etc/workerd:ro",
		"--entrypoint", "/usr/local/bin/workerd",
		workerdTestImage,
		"serve", "/etc/workerd/config.capnp", "--verbose",
	)
	cmd.Stdout = &logs
	cmd.Stderr = &logs
	if err := cmd.Start(); err != nil {
		t.Fatalf("failed to start workerd: %v", err)
	}
	t.Cleanup(func() {
		_ = exec.Command("docker", "rm", "-f", containerName).Run()
		_ = cmd.Wait()
	})

	ready := false
	for i := 0; i < 40; i++ {
		resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/healthz", healthPort))
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(150 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("workerd health never became ready\nlogs:\n%s", logs.String())
	}

	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err != nil {
		t.Fatalf("GET worker failed: %v", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from worker, got %d: %s\nlogs:\n%s", resp.StatusCode, string(raw), logs.String())
	}

	var body map[string]any
	if err := json.Unmarshal(raw, &body); err != nil {
		t.Fatalf("decode response failed: %v (%s)", err, string(raw))
	}
	if body["unconfCode"] != "downstream_not_configured" {
		t.Fatalf("expected unconfCode=downstream_not_configured, got %v", body["unconfCode"])
	}
	gotVecs, ok := body["got"].([]any)
	if !ok || len(gotVecs) != 1 {
		t.Fatalf("expected getByIds to unwrap VectorizeVector[], got %v", body["got"])
	}
	desc, ok := body["desc"].(map[string]any)
	if !ok || desc["name"] != "prod-docs" {
		t.Fatalf("expected describe().name=prod-docs, got %v", body["desc"])
	}

	mu.Lock()
	defer mu.Unlock()
	if len(recorded) != 7 {
		t.Fatalf("expected 7 Vectorize RPC calls, got %d (%v)", len(recorded), recorded)
	}
}

func vectorizeFreePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("net.Listen: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port
}
