package capnpgen

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestMediaBindingRegistrationAndRender(t *testing.T) {
	t.Setenv("BINDING_MEDIA_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	renderer, ok := LookupNativeBinding("media")
	if !ok {
		t.Fatal("expected init() to register media binding renderer")
	}
	if renderer.Key() != MediaBindingKey {
		t.Fatalf("expected key %q, got %q", MediaBindingKey, renderer.Key())
	}
	if _, ok := LookupNativeBindingByKey("media"); !ok {
		t.Fatal("expected LookupNativeBindingByKey(\"media\") to succeed")
	}
	if got := CanonicalBindingKey("media"); got != "media" {
		t.Fatalf("expected CanonicalBindingKey(\"media\") == \"media\", got %q", got)
	}

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "video-worker", Namespace: "media-ns"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "video-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:   "MEDIA",
					Type:   "media",
					Config: v1alpha1.MustJSON(map[string]any{"provider": "ffmpeg"}),
				},
			},
		},
	}

	in := RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc:8081",
		RPCAuthToken:   "rpc-secret",
	}

	out1, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}
	out2, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate #2 failed: %v", err)
	}
	if out1.ConfigCapnp != out2.ConfigCapnp || out1.ConfigHash != out2.ConfigHash {
		t.Fatal("expected deterministic config.capnp output for media binding")
	}

	checks := []string{
		`name = "workerd-operator:media-binding"`,
		`esModule = embed "extensions/media-binding.js"`,
		`internal = true`,
		`name = "MEDIA"`,
		`moduleName = "workerd-operator:media-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"bindingName\":\"MEDIA\"`,
		`\"worker\":\"video-worker\"`,
		`\"namespace\":\"media-ns\"`,
		`\"provider\":\"ffmpeg\"`,
		`name = "erlang-rpc"`,
		`workerd-rpc:8081`,
		`X-Workerd-Operator-Token`,
		`rpc-secret`,
	}
	for _, want := range checks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n--- config.capnp ---\n%s", want, out1.ConfigCapnp)
		}
	}

	extBytes, exists := out1.Extensions[MediaBindingFile]
	if !exists || len(extBytes) == 0 {
		t.Fatalf("expected %s in RenderOutput.Extensions", MediaBindingFile)
	}
	if string(extBytes) != MediaBindingShimJS {
		t.Fatal("expected extension bytes to match MediaBindingShimJS")
	}
}

func TestMediaBindingDisabledErrors(t *testing.T) {
	baseWorker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "video-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Bindings: []v1alpha1.BindingSpec{
				{Name: "MEDIA", Type: "media"},
			},
		},
	}
	baseMods := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	t.Run("disabled_via_env_var", func(t *testing.T) {
		t.Setenv("BINDING_MEDIA_ENABLED", "false")
		t.Setenv("BINDINGS_CONFIG_JSON", "")
		if BindingEnabled("media") {
			t.Fatal("expected BindingEnabled(\"media\") == false")
		}
		_, err := Generate(RenderInput{
			Worker:         baseWorker,
			Modules:        baseMods,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got %v", err)
		}
		if disabledErr.Key != "media" || disabledErr.BindingName != "MEDIA" || disabledErr.BindingType != "media" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("disabled_via_bindings_config_json", func(t *testing.T) {
		t.Setenv("BINDING_MEDIA_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"media":{"enabled":false}}`)
		if BindingEnabled("media") {
			t.Fatal("expected BindingEnabled(\"media\") == false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         baseWorker,
			Modules:        baseMods,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if _, ok := IsBindingDisabledError(err); !ok {
			t.Fatalf("expected *BindingDisabledError, got %v", err)
		}
	})

	t.Run("disabled_via_binding_toggles", func(t *testing.T) {
		t.Setenv("BINDING_MEDIA_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         baseWorker,
			Modules:        baseMods,
			BindingToggles: map[string]bool{"media": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if _, ok := IsBindingDisabledError(err); !ok {
			t.Fatalf("expected *BindingDisabledError, got %v", err)
		}
	})

	t.Run("requires_rpc_address", func(t *testing.T) {
		t.Setenv("BINDING_MEDIA_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:  baseWorker,
			Modules: baseMods,
		})
		if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
			t.Fatalf("expected RPCHTTPAddress error, got %v", err)
		}
	})
}

func TestMediaBindingJSShimBehavior(t *testing.T) {
	nodeBin, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not installed; skipping JS shim runtime execution test")
	}

	tmpDir := t.TempDir()
	shimPath := filepath.Join(tmpDir, "media-binding.mjs")
	if err := os.WriteFile(shimPath, []byte(MediaBindingShimJS), 0o600); err != nil {
		t.Fatalf("write shim: %v", err)
	}

	driver := `
import assert from "node:assert/strict";
import createMediaBinding from "./media-binding.mjs";

const calls = [];
const mockRpc = {
  async fetch(url, init) {
    calls.push({ url, init });
    if (url.endsWith("/transform")) {
      const ct = (init.headers["content-type"] || "").toLowerCase();
      if (ct === "application/json") {
        const body = JSON.parse(init.body);
        if (body.source_url === "https://unconfigured.example/v.mp4") {
          return new Response(JSON.stringify({
            ok: false,
            error: { code: "downstream_not_configured", message: "Set BINDING_MEDIA_ENDPOINT" }
          }), { status: 412, headers: { "content-type": "application/json" } });
        }
        return new Response(JSON.stringify({
          ok: true,
          result: {
            content_type: "audio/mpeg",
            data_base64: Buffer.from("mp3-from-url").toString("base64"),
          }
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      assert.equal(init.headers["x-worker-name"], "demo-worker");
      const transforms = JSON.parse(init.headers["x-media-transforms"]);
      const output = JSON.parse(init.headers["x-media-output"]);
      assert.equal(transforms.length, 2);
      assert.equal(transforms[0].width, 640);
      assert.equal(transforms[1].fit, "cover");
      assert.equal(output.mode, "frame");
      assert.equal(output.format, "jpeg");
      return new Response(new Uint8Array([0xff, 0xd8, 0xff, 0x01]), {
        status: 200,
        headers: { "content-type": "image/jpeg", "x-media-provider": "ffmpeg", "x-media-mode": "frame" }
      });
    }
    if (url.endsWith("/probe")) {
      return new Response(JSON.stringify({
        ok: true,
        result: { duration: 42.5, width: 1920, height: 1080, codec: "h264" }
      }), { status: 200, headers: { "content-type": "application/json" } });
    }
    return new Response("not found", { status: 404 });
  }
};

const MEDIA = createMediaBinding({
  rpc: mockRpc,
  meta: { worker: "demo-worker", namespace: "prod", bindingName: "MEDIA", config: {} }
});

// 1. ReadableStream -> chained transform() -> output({ mode: "frame", format: "jpeg" })
const stream = new ReadableStream({
  start(c) {
    c.enqueue(new TextEncoder().encode("part1-"));
    c.enqueue(new TextEncoder().encode("part2"));
    c.close();
  }
});

const result = MEDIA
  .input(stream)
  .transform({ width: 640, height: 360 })
  .transform({ fit: "cover" })
  .output({ mode: "frame", format: "jpeg", time: "5s" });

assert.equal(result.contentType(), "image/jpeg");

const resp = await result.response();
assert.equal(resp.status, 200);
assert.equal(resp.headers.get("content-type"), "image/jpeg");
assert.equal(resp.headers.get("x-media-provider"), "ffmpeg");
const respBytes = new Uint8Array(await resp.arrayBuffer());
assert.deepEqual(Array.from(respBytes), [0xff, 0xd8, 0xff, 0x01]);

// Calling media() reuses cached execution (no duplicate rpc.fetch call)
const mediaStream = await result.media();
const reader = mediaStream.getReader();
const firstChunk = await reader.read();
assert.equal(firstChunk.done, false);
assert.deepEqual(Array.from(firstChunk.value), [0xff, 0xd8, 0xff, 0x01]);
assert.equal(calls.length, 1);

// 2. URL input -> JSON transform -> base64 decode
const audioRes = await MEDIA
  .input("https://cdn.example.com/clip.mp4")
  .output({ mode: "audio", format: "mp3" })
  .response();
assert.equal(audioRes.headers.get("content-type"), "audio/mpeg");
assert.equal(await audioRes.text(), "mp3-from-url");

// 3. probe()
const probed = await MEDIA.probe(new Uint8Array([1, 2, 3, 4]));
assert.equal(probed.duration, 42.5);
assert.equal(probed.codec, "h264");

// 4. 412 downstream_not_configured error propagation
let caught = null;
try {
  await MEDIA.input("https://unconfigured.example/v.mp4").output({ mode: "video" }).response();
} catch (err) {
  caught = err;
}
assert.ok(caught, "expected 412 error to be thrown");
assert.equal(caught.status, 412);
assert.equal(caught.code, "downstream_not_configured");
console.log("MEDIA_SHIM_OK");
`
	driverPath := filepath.Join(tmpDir, "test-driver.mjs")
	if err := os.WriteFile(driverPath, []byte(driver), 0o600); err != nil {
		t.Fatalf("write driver: %v", err)
	}

	cmd := exec.Command(nodeBin, driverPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node shim test failed: %v\noutput:\n%s", err, string(out))
	}
	if !strings.Contains(string(out), "MEDIA_SHIM_OK") {
		t.Fatalf("expected MEDIA_SHIM_OK marker, got:\n%s", string(out))
	}
}
