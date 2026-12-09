package capnpgen

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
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

func TestStreamBindingRegistration(t *testing.T) {
	r, ok := LookupNativeBinding("stream")
	if !ok {
		t.Fatal("expected stream native binding to be registered via init()")
	}
	if r.Key() != StreamBindingKey {
		t.Fatalf("expected Key()=%q, got %q", StreamBindingKey, r.Key())
	}
	if got := CanonicalBindingKey("stream"); got != "stream" {
		t.Fatalf("expected CanonicalBindingKey(stream)=stream, got %q", got)
	}
	byKey, ok := LookupNativeBindingByKey("stream")
	if !ok || byKey.Key() != "stream" {
		t.Fatalf("expected LookupNativeBindingByKey(stream) to succeed, got %v %v", byKey, ok)
	}
	types := r.WranglerTypes()
	if len(types) != 1 || types[0] != "stream" {
		t.Fatalf("unexpected WranglerTypes(): %v", types)
	}
}

func TestStreamBindingDisabledReturnsBindingDisabledError(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "video-app", Namespace: "media"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "video-app",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "STREAM", Type: "stream"},
			},
		},
	}

	t.Run("env_toggle_false", func(t *testing.T) {
		t.Setenv("BINDING_STREAM_ENABLED", "false")
		if BindingEnabled("stream") {
			t.Fatal("expected BindingEnabled(stream) to be false")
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
		if disabledErr.Key != "stream" || disabledErr.BindingName != "STREAM" || disabledErr.BindingType != "stream" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("json_config_disabled", func(t *testing.T) {
		t.Setenv("BINDING_STREAM_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"stream":{"enabled":false}}`)
		if BindingEnabled("stream") {
			t.Fatal("expected BindingEnabled(stream) to be false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "stream" {
			t.Fatalf("expected *BindingDisabledError for stream, got: %v", err)
		}
	})

	t.Run("cluster_binding_toggles", func(t *testing.T) {
		t.Setenv("BINDING_STREAM_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"stream": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "stream" {
			t.Fatalf("expected *BindingDisabledError via BindingToggles, got: %v", err)
		}
	})
}

func TestStreamBindingRenderAndShimAPI(t *testing.T) {
	t.Setenv("BINDING_STREAM_ENABLED", "true")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "stream-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "stream-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name: "STREAM",
					Type: "stream",
					Config: &apiextensionsv1.JSON{
						Raw: []byte(`{"provider":"mux"}`),
					},
				},
			},
		},
	}
	modules := []ModuleFile{
		{
			Name: "index.js",
			Type: "esm",
			Data: []byte(`export default { async fetch(_req, env) { const list = await env.STREAM.list(); return Response.json(list); } }`),
		},
	}

	// Missing RPCHTTPAddress must return an error.
	if _, err := Generate(RenderInput{Worker: worker, Modules: modules}); err == nil {
		t.Fatal("expected error when RPCHTTPAddress is empty for stream binding")
	}

	out, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        modules,
		RPCHTTPAddress: "workerd-rpc.default.svc.cluster.local:8081",
		RPCAuthToken:   "stream-rpc-token",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	capnpChecks := []string{
		`name = "workerd-operator:stream-binding"`,
		`esModule = embed "extensions/stream-binding.js"`,
		`internal = true`,
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.default.svc.cluster.local:8081"`,
		`name = "STREAM"`,
		`moduleName = "workerd-operator:stream-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"bindingName\":\"STREAM\"`,
		`\"bindingType\":\"stream\"`,
		`\"provider\":\"mux\"`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out.ConfigCapnp)
		}
	}

	shimBytes, ok := out.Extensions[StreamBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected %q in RenderOutput.Extensions", StreamBindingFile)
	}
	shim := string(shimBytes)
	jsChecks := []string{
		`export default function createStreamBinding(innerEnv)`,
		`http://erlang-rpc.internal/rpc/v1/native/stream/`,
		`async upload(dataOrUrl, opts = {})`,
		`async get(uid)`,
		`async list(opts = {})`,
		`async delete(uid)`,
		`async createDirectUpload(opts = {})`,
		`async createLiveInput(opts = {})`,
		`async createSignedToken(uid, opts = {})`,
		`video(uid)`,
		`watermarks:`,
		`liveInputs:`,
		`callStream("upload"`,
		`callStream("video_get"`,
		`callStream("video_update"`,
		`callStream("video_delete"`,
		`callStream("video_sign"`,
		`callStream("create_direct_upload"`,
		`callStream("create_live_input"`,
		`callStream("watermarks_list"`,
		`callStream("watermarks_create"`,
		`callStream("watermarks_delete"`,
	}
	for _, want := range jsChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected stream-binding.js shim to contain %q", want)
		}
	}
}

func TestStreamBindingRealWorkerdRuntime(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd stream runtime test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}

	t.Setenv("BINDING_STREAM_ENABLED", "true")

	var (
		mu      sync.Mutex
		seenOps []string
	)
	rpcServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.URL.Path, "/rpc/v1/native/stream/") {
			http.NotFound(w, r)
			return
		}
		op := strings.TrimPrefix(r.URL.Path, "/rpc/v1/native/stream/")
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)

		mu.Lock()
		seenOps = append(seenOps, op)
		mu.Unlock()

		w.Header().Set("Content-Type", "application/json")
		if op == "video_get" && payload["uid"] == "unconfigured-check" {
			w.WriteHeader(http.StatusPreconditionFailed)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": false,
				"error": map[string]any{
					"code":    "downstream_not_configured",
					"message": "Configure BINDING_STREAM_ENDPOINT",
				},
			})
			return
		}

		switch op {
		case "upload":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"uid":           "vid-100",
					"readyToStream": true,
					"hasDataB64":    payload["data_base64"] != nil && payload["data_base64"] != "",
					"url":           payload["url"],
				},
			})
		case "video_get":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"uid": payload["uid"], "readyToStream": true},
			})
		case "list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"videos": []any{map[string]any{"uid": "vid-100"}}, "total": 1},
			})
		case "video_delete":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"uid": payload["uid"], "deleted": true},
			})
		case "create_direct_upload":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"uid": "up-1", "uploadURL": "https://upload.example.test/up-1"},
			})
		case "create_live_input":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"uid": "live-1", "rtmps": map[string]any{"url": "rtmps://live.test/app", "streamKey": "sk-1"}},
			})
		case "video_sign":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"uid": payload["uid"], "token": "hdr.payload.sig"},
			})
		case "watermarks_list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"watermarks": []any{}, "total": 0},
			})
		default:
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": map[string]any{"code": "unsupported_op", "message": op}})
		}
	}))
	defer rpcServer.Close()

	workerJS := `export default {
  async fetch(_req, env) {
    const upBin = await env.STREAM.upload(new Uint8Array([1, 2, 3, 4]), { meta: { title: "bin" } });
    const upUrl = await env.STREAM.upload("https://cdn.example.com/a.mp4", { meta: { title: "url" } });
    const got = await env.STREAM.get("vid-100");
    const listed = await env.STREAM.list({ limit: 5 });
    const direct = await env.STREAM.createDirectUpload({ maxDurationSeconds: 600 });
    const live = await env.STREAM.createLiveInput({ meta: { name: "stage" } });
    const signed = await env.STREAM.video("vid-100").createSignedToken({ expiresIn: 300 });
    const watermarks = await env.STREAM.watermarks.list();
    const deleted = await env.STREAM.delete("vid-100");
    let err412 = null;
    try {
      await env.STREAM.get("unconfigured-check");
    } catch (e) {
      err412 = { code: e.code, status: e.status };
    }
    return Response.json({
      upBin, upUrl, got, listed, direct, live, signed, watermarks, deleted, err412
    });
  },
};`

	httpPort := freePort(t)
	healthPort := freePort(t)
	rpcAddr := strings.TrimPrefix(rpcServer.URL, "http://")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "stream-rt", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "stream-rt",
			MainModule: "index.js",
			Bindings:   []v1alpha1.BindingSpec{{Name: "STREAM", Type: "stream"}},
		},
	}
	modules := []ModuleFile{{Name: "index.js", SafeKey: "index.js", Type: "esm", Data: []byte(workerJS)}}

	rendered, err := Generate(RenderInput{
		Worker:          worker,
		Modules:         modules,
		RPCHTTPAddress:  rpcAddr,
		HTTPAddress:     fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:   fmt.Sprintf("127.0.0.1:%d", healthPort),
		ShutdownDelayMs: 100,
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	tmpDir := t.TempDir()
	_ = os.Chmod(tmpDir, 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "extensions"), 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "modules"), 0o755)
	_ = os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(rendered.ConfigCapnp), 0o644)
	for name, data := range rendered.Extensions {
		_ = os.WriteFile(filepath.Join(tmpDir, "extensions", name), data, 0o644)
	}
	for _, m := range modules {
		_ = os.WriteFile(filepath.Join(tmpDir, "modules", m.SafeKey), m.Data, 0o644)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	containerName := fmt.Sprintf("workerd-stream-test-%d", time.Now().UnixNano())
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
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("workerd did not become ready:\n%s", logs.String())
	}

	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err != nil {
		t.Fatalf("worker HTTP GET failed: %v\nlogs:\n%s", err, logs.String())
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK from stream worker, got %d: %s\nlogs:\n%s", resp.StatusCode, string(body), logs.String())
	}

	var got map[string]any
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("decode worker response: %v (%s)", err, string(body))
	}
	if upBin := got["upBin"].(map[string]any); upBin["hasDataB64"] != true {
		t.Fatalf("expected binary upload to send data_base64, got %v", upBin)
	}
	if upUrl := got["upUrl"].(map[string]any); upUrl["url"] != "https://cdn.example.com/a.mp4" {
		t.Fatalf("expected URL upload to send url, got %v", upUrl)
	}
	if direct := got["direct"].(map[string]any); direct["uploadURL"] != "https://upload.example.test/up-1" {
		t.Fatalf("unexpected createDirectUpload result: %v", direct)
	}
	if live := got["live"].(map[string]any); live["uid"] != "live-1" {
		t.Fatalf("unexpected createLiveInput result: %v", live)
	}
	if signed := got["signed"].(map[string]any); signed["token"] != "hdr.payload.sig" {
		t.Fatalf("unexpected video.createSignedToken result: %v", signed)
	}
	if err412 := got["err412"].(map[string]any); err412["code"] != "downstream_not_configured" || err412["status"] != float64(412) {
		t.Fatalf("expected 412 downstream_not_configured error propagation, got %v", err412)
	}
}
