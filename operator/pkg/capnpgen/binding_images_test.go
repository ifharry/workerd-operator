package capnpgen

import (
	"os/exec"
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestImagesBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("images")
	if !ok {
		t.Fatal("expected 'images' native binding to be registered via init()")
	}
	if plugin.Key() != ImagesBindingKey {
		t.Fatalf("expected key %q, got %q", ImagesBindingKey, plugin.Key())
	}
	if _, ok := LookupNativeBindingByKey(ImagesBindingKey); !ok {
		t.Fatalf("expected LookupNativeBindingByKey(%q) to succeed", ImagesBindingKey)
	}
	if got := CanonicalBindingKey("images"); got != ImagesBindingKey {
		t.Fatalf("expected CanonicalBindingKey(images)=%q, got %q", ImagesBindingKey, got)
	}
	types := plugin.WranglerTypes()
	if len(types) != 1 || types[0] != "images" {
		t.Fatalf("unexpected WranglerTypes: %v", types)
	}
}

func TestImagesBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	makeWorker := func() *v1alpha1.Worker {
		return &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "img-worker", Namespace: "media"},
			Spec: v1alpha1.WorkerSpec{
				MainModule: "index.js",
				Bindings: []v1alpha1.BindingSpec{
					{Name: "IMAGES", Type: "images"},
				},
			},
		}
	}

	t.Run("disabled via BINDING_IMAGES_ENABLED=false", func(t *testing.T) {
		t.Setenv("BINDINGS_CONFIG_JSON", "")
		t.Setenv("BINDING_IMAGES_ENABLED", "false")
		if BindingEnabled("images") {
			t.Fatal("expected BindingEnabled(images) == false")
		}
		_, err := Generate(RenderInput{
			Worker:         makeWorker(),
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
		if disabledErr.Key != "images" || disabledErr.BindingName != "IMAGES" || disabledErr.BindingType != "images" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("disabled via BINDINGS_CONFIG_JSON", func(t *testing.T) {
		t.Setenv("BINDING_IMAGES_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"images":{"enabled":false}}`)
		if BindingEnabled("images") {
			t.Fatal("expected BindingEnabled(images) == false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         makeWorker(),
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if disabledErr, ok := IsBindingDisabledError(err); !ok || disabledErr.Key != "images" {
			t.Fatalf("expected *BindingDisabledError for images, got: %v", err)
		}
	})

	t.Run("disabled via RenderInput BindingToggles", func(t *testing.T) {
		t.Setenv("BINDING_IMAGES_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         makeWorker(),
			Modules:        baseModules,
			BindingToggles: map[string]bool{"images": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		if disabledErr, ok := IsBindingDisabledError(err); !ok || disabledErr.Key != "images" {
			t.Fatalf("expected *BindingDisabledError for images, got: %v", err)
		}
	})
}

func TestImagesBindingRenderCapnpAndShim(t *testing.T) {
	t.Setenv("BINDINGS_CONFIG_JSON", "")
	t.Setenv("BINDING_IMAGES_ENABLED", "true")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "image-optimizer", Namespace: "media"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "image-optimizer",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:   "IMAGES",
					Type:   "images",
					Config: &apiextensionsv1.JSON{Raw: []byte(`{"provider":"imgproxy"}`)},
				},
			},
		},
	}
	modules := []ModuleFile{
		{
			Name: "index.js",
			Type: "esm",
			Data: []byte(`export default { async fetch(req, env) { return (await env.IMAGES.input(req.body).transform({ width: 200 }).output({ format: "image/webp" })).response(); } }`),
		},
	}

	// Missing RPCHTTPAddress must return an error.
	if _, err := Generate(RenderInput{Worker: worker, Modules: modules}); err == nil {
		t.Fatal("expected error when RPCHTTPAddress is omitted for images binding")
	}

	out1, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        modules,
		RPCHTTPAddress: "workerd-rpc.media.svc:8081",
		RPCAuthToken:   "img-rpc-tok",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	// Determinism check
	out2, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        modules,
		RPCHTTPAddress: "workerd-rpc.media.svc:8081",
		RPCAuthToken:   "img-rpc-tok",
	})
	if err != nil {
		t.Fatalf("second Generate failed: %v", err)
	}
	if out1.ConfigHash != out2.ConfigHash || out1.ConfigCapnp != out2.ConfigCapnp {
		t.Fatal("expected deterministic config.capnp output and hash for images binding")
	}

	capnpChecks := []string{
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.media.svc:8081"`,
		`X-Workerd-Operator-Token`,
		`img-rpc-tok`,
		`name = "workerd-operator:images-binding"`,
		`esModule = embed "extensions/images-binding.js"`,
		`internal = true`,
		`name = "IMAGES"`,
		`moduleName = "workerd-operator:images-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"bindingName\":\"IMAGES\"`,
		`\"worker\":\"image-optimizer\"`,
		`\"namespace\":\"media\"`,
		`\"provider\":\"imgproxy\"`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[ImagesBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q to be emitted", ImagesBindingFile)
	}
	shimStr := string(shimBytes)
	shimChecks := []string{
		`http://erlang-rpc.internal/rpc/v1/native/images`,
		`input(stream)`,
		`info(stream)`,
		`transform(options`,
		`draw(overlay`,
		`output(options`,
		`contentType()`,
		`image()`,
		`response()`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shimStr, want) {
			t.Errorf("expected images-binding.js shim to contain %q", want)
		}
	}
}

func TestImagesBindingShimJSRuntime(t *testing.T) {
	nodeBin, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node binary not found; skipping JS shim runtime execution test")
	}

	// Execute the embedded ES module shim directly in Node.js with a mock rpc.fetch
	// to verify the full Cloudflare Images fluent API + 412 downstream_not_configured handling.
	harness := `
const { default: createImagesBinding } = await import(
  "data:text/javascript;base64," + Buffer.from(process.env.SHIM_JS, "utf8").toString("base64")
);

const calls = [];
let mode = "ok";

const mockRpc = {
  async fetch(url, init) {
    const body = JSON.parse(init.body);
    calls.push({ url, headers: init.headers, body });
    if (mode === "unconfigured") {
      return new Response(JSON.stringify({
        ok: false,
        error: { code: "downstream_not_configured", message: "Configure BINDING_IMAGES_ENDPOINT" }
      }), { status: 412, headers: { "content-type": "application/json" } });
    }
    if (url.endsWith("/info")) {
      return new Response(JSON.stringify({
        ok: true,
        result: { format: "image/png", fileSize: 1234, width: 640, height: 480 }
      }), { status: 200, headers: { "content-type": "application/json" } });
    }
    if (url.endsWith("/transform")) {
      return new Response(JSON.stringify({
        ok: true,
        result: {
          image_base64: Buffer.from("WEBP_OUT_BYTES").toString("base64"),
          content_type: "image/webp",
          size: 14
        }
      }), { status: 200, headers: { "content-type": "application/json" } });
    }
    return new Response("not found", { status: 404 });
  }
};

const IMAGES = createImagesBinding({
  rpc: mockRpc,
  meta: { worker: "img-test", namespace: "default", bindingName: "IMAGES" }
});

const makeStream = (str) => new ReadableStream({
  start(c) {
    c.enqueue(new TextEncoder().encode(str));
    c.close();
  }
});

// 1. info(stream)
const info = await IMAGES.info(makeStream("PNG_IN"));
if (info.format !== "image/png" || info.width !== 640 || info.height !== 480 || info.fileSize !== 1234) {
  throw new Error("unexpected info: " + JSON.stringify(info));
}

// 2. input(stream).transform().draw(overlay).draw(transformer).output()
const watermark = IMAGES.input(makeStream("WM_IN")).transform({ width: 48 });
const out = await IMAGES.input(makeStream("BASE_IN"))
  .transform({ width: 300, height: 200, fit: "cover" })
  .transform({ rotate: 90 })
  .draw(makeStream("OV_IN"), { opacity: 0.5, bottom: 10, right: 10 })
  .draw(watermark, { top: 5, left: 5 })
  .output({ format: "image/webp", quality: 85 });

if (out.contentType() !== "image/webp") {
  throw new Error("unexpected contentType: " + out.contentType());
}
const resp = out.response();
if (resp.headers.get("content-type") !== "image/webp") {
  throw new Error("unexpected response content-type: " + resp.headers.get("content-type"));
}
const respText = await resp.text();
if (respText !== "WEBP_OUT_BYTES") {
  throw new Error("unexpected response body: " + respText);
}
const imgStreamText = await new Response(out.image()).text();
if (imgStreamText !== "WEBP_OUT_BYTES") {
  throw new Error("unexpected image() stream body: " + imgStreamText);
}

const txCall = calls[1];
if (txCall.body.transforms.length !== 2 || txCall.body.overlays.length !== 2) {
  throw new Error("unexpected transform payload: " + JSON.stringify(txCall.body));
}
if (txCall.body.overlays[1].transforms[0].width !== 48) {
  throw new Error("nested ImageTransformer draw transforms not preserved");
}

// 3. 412 downstream_not_configured error propagation
mode = "unconfigured";
let gotErr = null;
try {
  await IMAGES.info(makeStream("PNG_IN"));
} catch (e) {
  gotErr = e;
}
if (!gotErr || gotErr.code !== "downstream_not_configured" || gotErr.status !== 412) {
  throw new Error("expected 412 downstream_not_configured error, got: " + JSON.stringify(gotErr));
}

console.log("IMAGES_SHIM_OK");
`
	cmd := exec.Command(nodeBin, "--input-type=module", "-e", harness)
	cmd.Env = append(cmd.Environ(), "SHIM_JS="+ImagesBindingShimJS)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node shim runtime test failed: %v\noutput:\n%s", err, string(out))
	}
	if !strings.Contains(string(out), "IMAGES_SHIM_OK") {
		t.Fatalf("expected IMAGES_SHIM_OK marker, got:\n%s", string(out))
	}
}
