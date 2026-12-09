package grpcweb_test

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"google.golang.org/protobuf/proto"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/grpcweb"
	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func newTestServer(t *testing.T, authMode string) (*server.Server, *store.MemoryStore) {
	t.Helper()
	cfg := config.Config{
		Port:              8787,
		APIToken:          "test-admin-token",
		AccountID:         "acct-1",
		AccountName:       "Test Account",
		UserEmail:         "dev@workerd.local",
		Subdomain:         "test-sub",
		PublicBaseURL:     "http://localhost:8787",
		PublicDomain:      "edge.workerd.local",
		BackendMode:       "memory",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
		POPID:             "pop-us-east",
		POPRegion:         "us-east-1",
		POPCoast:          "east",
		POPRole:           "primary_ingress",
		AuthMode:          authMode,
		AuthAdminUser:     "admin",
		AuthAdminEmail:    "admin@workerd.local",
		AuthAdminPassword: "secret-password",
		AuthSessionSecret: "0123456789abcdef0123456789abcdef",
		BrandName:         "Workerd Operator",
		BrandAccentColor:  "#F6821F",
	}
	mem := store.NewMemoryStore(cfg, nil)
	srv := server.New(cfg, mem, nil)
	return srv, mem
}

func callGRPCWebJSON(t *testing.T, h http.Handler, path string, reqObj any, headers map[string]string) (*httptest.ResponseRecorder, []byte, map[string]string) {
	t.Helper()
	payload, err := json.Marshal(reqObj)
	if err != nil {
		t.Fatalf("marshal json: %v", err)
	}
	framed := grpcweb.EncodeDataFrame(payload)
	req := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(framed))
	req.Header.Set("Content-Type", "application/grpc-web+json")
	req.Header.Set("X-Grpc-Web", "1")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)

	frames, err := grpcweb.DecodeFrames(rec.Body.Bytes())
	if err != nil {
		t.Fatalf("decode gRPC-Web frames for %s: %v (raw=%q)", path, err, rec.Body.String())
	}
	var data []byte
	var trailers map[string]string
	for _, f := range frames {
		switch f.Flags {
		case grpcweb.FrameFlagData:
			data = f.Payload
		case grpcweb.FrameFlagTrailer:
			trailers = grpcweb.ParseTrailers(f.Payload)
		}
	}
	if trailers == nil {
		t.Fatalf("missing 0x80 trailer frame for %s", path)
	}
	return rec, data, trailers
}

func TestGRPCWebAllWireFormatsAndFraming(t *testing.T) {
	srv, _ := newTestServer(t, "optional")

	// Deploy a worker first using application/grpc-web+json with snake_case input to verify dual case support.
	rec, data, trailers := callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/DeployWorker", map[string]any{
		"name":        "hello",
		"code":        "export default { fetch() { return new Response('hi'); } }",
		"main_module": "index.js",
		"scaling": map[string]any{
			"min_isolates":             1,
			"max_isolates":             6,
			"max_requests_per_isolate": 25,
		},
	}, nil)
	if rec.Code != http.StatusOK || trailers["grpc-status"] != "0" {
		t.Fatalf("DeployWorker failed: http=%d trailers=%v body=%s", rec.Code, trailers, string(data))
	}
	if got := rec.Header().Get("Access-Control-Expose-Headers"); got == "" {
		t.Fatalf("missing Access-Control-Expose-Headers")
	}

	// 1. application/grpc-web+json -> verify camelCase output + 5-byte frames + trailer
	rec, data, trailers = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/ListWorkers", map[string]any{}, nil)
	if rec.Header().Get("Content-Type") != "application/grpc-web+json" || trailers["grpc-status"] != "0" {
		t.Fatalf("ListWorkers grpc-web+json failed: ct=%s trailers=%v", rec.Header().Get("Content-Type"), trailers)
	}
	var listJSON map[string]any
	if err := json.Unmarshal(data, &listJSON); err != nil {
		t.Fatalf("unmarshal ListWorkers json: %v", err)
	}
	workers, _ := listJSON["workers"].([]any)
	if len(workers) != 1 {
		t.Fatalf("expected 1 worker, got %d", len(workers))
	}

	// 2. application/grpc-web-text+json (base64 framed)
	b64Req := base64.StdEncoding.EncodeToString(grpcweb.EncodeDataFrame([]byte(`{"name":"hello"}`)))
	req := httptest.NewRequest(http.MethodPost, "/grpc/workerd.v1.WorkerService/GetWorker", bytes.NewBufferString(b64Req))
	req.Header.Set("Content-Type", "application/grpc-web-text+json")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/grpc-web-text+json" {
		t.Fatalf("grpc-web-text+json failed: code=%d ct=%s", rec.Code, rec.Header().Get("Content-Type"))
	}
	rawFrames, err := base64.StdEncoding.DecodeString(rec.Body.String())
	if err != nil {
		t.Fatalf("base64 decode grpc-web-text+json: %v", err)
	}
	frames, err := grpcweb.DecodeFrames(rawFrames)
	if err != nil || len(frames) != 2 || frames[0].Flags != 0x00 || frames[1].Flags != 0x80 {
		t.Fatalf("unexpected grpc-web-text+json frames: err=%v len=%d", err, len(frames))
	}
	if tr := grpcweb.ParseTrailers(frames[1].Payload); tr["grpc-status"] != "0" {
		t.Fatalf("expected grpc-status 0, got %v", tr)
	}

	// 3. application/grpc-web+proto (real protobuf wire format!)
	protoReqBytes, _ := proto.Marshal(&pb.GetWorkerRequest{Name: "hello"})
	req = httptest.NewRequest(http.MethodPost, "/grpc/workerd.v1.WorkerService/GetWorker", bytes.NewReader(grpcweb.EncodeDataFrame(protoReqBytes)))
	req.Header.Set("Content-Type", "application/grpc-web+proto")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/grpc-web+proto" {
		t.Fatalf("grpc-web+proto failed: code=%d ct=%s", rec.Code, rec.Header().Get("Content-Type"))
	}
	frames, err = grpcweb.DecodeFrames(rec.Body.Bytes())
	if err != nil || len(frames) != 2 {
		t.Fatalf("decode grpc-web+proto frames failed: err=%v len=%d", err, len(frames))
	}
	var gotProto pb.GetWorkerResponse
	if err := proto.Unmarshal(frames[0].Payload, &gotProto); err != nil {
		t.Fatalf("proto.Unmarshal GetWorkerResponse: %v", err)
	}
	if gotProto.GetWorker().GetSummary().GetName() != "hello" || gotProto.GetWorker().GetSummary().GetScaling().GetMaxRequestsPerIsolate() != 25 {
		t.Fatalf("unexpected proto worker response: %+v", gotProto.GetWorker().GetSummary())
	}

	// 4. application/grpc-web-text+proto (base64 protobuf wire format!)
	b64Proto := base64.StdEncoding.EncodeToString(grpcweb.EncodeDataFrame(protoReqBytes))
	req = httptest.NewRequest(http.MethodPost, "/grpc/workerd.v1.WorkerService/GetWorker", bytes.NewBufferString(b64Proto))
	req.Header.Set("Content-Type", "application/grpc-web-text+proto")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/grpc-web-text+proto" {
		t.Fatalf("grpc-web-text+proto failed: code=%d ct=%s", rec.Code, rec.Header().Get("Content-Type"))
	}
	decBin, err := base64.StdEncoding.DecodeString(rec.Body.String())
	if err != nil {
		t.Fatalf("decode base64 proto: %v", err)
	}
	frames, err = grpcweb.DecodeFrames(decBin)
	if err != nil || len(frames) != 2 {
		t.Fatalf("decode text+proto frames: err=%v len=%d", err, len(frames))
	}
	var gotTextProto pb.GetWorkerResponse
	if err := proto.Unmarshal(frames[0].Payload, &gotTextProto); err != nil || gotTextProto.GetWorker().GetSummary().GetName() != "hello" {
		t.Fatalf("unmarshal text+proto failed: %v", err)
	}

	// 5. application/json (Connect-Web unary fallback!)
	req = httptest.NewRequest(http.MethodPost, "/grpc/workerd.v1.WorkerService/GetWorker", bytes.NewBufferString(`{"name":"hello"}`))
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Grpc-Status") != "0" {
		t.Fatalf("Connect-Web JSON failed: code=%d grpc-status=%s body=%s", rec.Code, rec.Header().Get("Grpc-Status"), rec.Body.String())
	}

	// 6. CORS preflight OPTIONS
	optReq := httptest.NewRequest(http.MethodOptions, "/grpc/workerd.v1.WorkerService/ListWorkers", nil)
	optReq.Header.Set("Origin", "http://localhost:5173")
	optRec := httptest.NewRecorder()
	srv.ServeHTTP(optRec, optReq)
	if optRec.Code != http.StatusNoContent {
		t.Fatalf("expected 204 for OPTIONS, got %d", optRec.Code)
	}
	if optRec.Header().Get("Access-Control-Allow-Origin") != "http://localhost:5173" {
		t.Fatalf("expected reflected origin, got %q", optRec.Header().Get("Access-Control-Allow-Origin"))
	}
}

func TestGRPCWebAllSixServicesEndToEnd(t *testing.T) {
	t.Setenv("BINDING_AI_ENABLED", "false")
	t.Setenv("BINDING_ANALYTICS_SQL_CLICKHOUSE_URL", "http://clickhouse.internal:8123")

	srv, mem := newTestServer(t, "optional")

	// Mock workerd upstream for InvokeWorker & TriggerCronNow
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Mock-Path", r.URL.Path)
		_, _ = io.WriteString(w, "worker-ok:"+r.URL.Path)
	}))
	defer upstream.Close()

	// --- 1. WorkerService ---
	_, data, tr := callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/DeployWorker", map[string]any{
		"name": "api-gw",
		"code": "export default { fetch() { return new Response('v1'); } }",
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("deploy v1 failed: %v %s", tr, string(data))
	}
	var depV1 map[string]any
	_ = json.Unmarshal(data, &depV1)
	v1ID := depV1["deployment"].(map[string]any)["versionId"].(string)

	// Deploy v2
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/DeployWorker", map[string]any{
		"name": "api-gw",
		"code": "export default { fetch() { return new Response('v2'); } }",
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("deploy v2 failed: %v", tr)
	}
	mem.SetWorkerServiceURL("api-gw", upstream.URL)

	// UpdateWorkerSettings
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/UpdateWorkerSettings", map[string]any{
		"name": "api-gw",
		"settings": map[string]any{
			"compatibilityDate":  "2026-10-01",
			"compatibilityFlags": []string{"nodejs_compat"},
			"placement":          "smart",
			"usageModel":         "unbound",
			"logpush":            true,
			"subdomainEnabled":   true,
		},
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("UpdateWorkerSettings failed: %v", tr)
	}
	if !bytes.Contains(data, []byte(`"smart"`)) || !bytes.Contains(data, []byte(`"unbound"`)) {
		t.Fatalf("expected smart placement & unbound usageModel, got: %s", string(data))
	}

	// UpdateWorkerScaling
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/UpdateWorkerScaling", map[string]any{
		"name": "api-gw",
		"scaling": map[string]any{
			"minIsolates":              2,
			"maxIsolates":              8,
			"maxRequestsPerIsolate":    40,
			"scaleUpThresholdPct":      80,
			"scaleDownCooldownSeconds": 30,
		},
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte(`"maxRequestsPerIsolate":40`)) {
		t.Fatalf("UpdateWorkerScaling failed: %v %s", tr, string(data))
	}

	// ListDeployments & RollbackDeployment back to v1
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/ListDeployments", map[string]any{"workerName": "api-gw"}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("ListDeployments failed: %v", tr)
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/RollbackDeployment", map[string]any{
		"workerName": "api-gw",
		"versionId":  v1ID,
		"message":    "rollback test",
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte(v1ID)) {
		t.Fatalf("RollbackDeployment failed: %v %s", tr, string(data))
	}

	// InvokeWorker & GetWorkerMetrics
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/InvokeWorker", map[string]any{
		"name": "api-gw",
		"path": "/ping",
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("worker-ok:/ping")) {
		t.Fatalf("InvokeWorker failed: %v %s", tr, string(data))
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/GetWorkerMetrics", map[string]any{"name": "api-gw"}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte(`"maxRequestsPerIsolate":40`)) {
		t.Fatalf("GetWorkerMetrics failed: %v %s", tr, string(data))
	}

	// --- 2. TriggerService ---
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.TriggerService/AddCustomDomain", map[string]any{
		"workerName":   "api-gw",
		"hostname":     "api.acme.example.com",
		"tlsSecretRef": "acme-tls",
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("api.acme.example.com")) {
		t.Fatalf("AddCustomDomain failed: %v %s", tr, string(data))
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.TriggerService/AddCustomRoute", map[string]any{
		"workerName": "api-gw",
		"pattern":    "*.acme.example.com/v1/*",
		"priority":   50,
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("*.acme.example.com/v1/*")) {
		t.Fatalf("AddCustomRoute failed: %v %s", tr, string(data))
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.TriggerService/UpdateCronTriggers", map[string]any{
		"workerName": "api-gw",
		"crons":      []string{"*/5 * * * *"},
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("UpdateCronTriggers failed: %v", tr)
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.TriggerService/TriggerCronNow", map[string]any{
		"workerName": "api-gw",
		"cron":       "*/5 * * * *",
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte(`"triggered":true`)) {
		t.Fatalf("TriggerCronNow failed: %v %s", tr, string(data))
	}

	// --- 3. BindingService (26 official bindings + Helm toggle + downstream metadata!) ---
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.BindingService/ListBindingCatalog", map[string]any{}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("ListBindingCatalog failed: %v", tr)
	}
	var catResp struct {
		TotalCount   int `json:"totalCount"`
		EnabledCount int `json:"enabledCount"`
		Bindings     []struct {
			Key                  string `json:"key"`
			Enabled              bool   `json:"enabled"`
			HelmFlag             string `json:"helmFlag"`
			RequiresDownstream   bool   `json:"requiresDownstream"`
			DownstreamConfigured bool   `json:"downstreamConfigured"`
			DownstreamProvider   string `json:"downstreamProvider"`
			DownstreamHint       string `json:"downstreamHint"`
		} `json:"bindings"`
	}
	if err := json.Unmarshal(data, &catResp); err != nil {
		t.Fatalf("unmarshal catalog: %v", err)
	}
	if catResp.TotalCount != 26 || len(catResp.Bindings) != 26 {
		t.Fatalf("expected 26 official bindings, got total=%d len=%d", catResp.TotalCount, len(catResp.Bindings))
	}
	if catResp.EnabledCount != 25 {
		t.Fatalf("expected 25 enabled bindings (ai disabled), got %d", catResp.EnabledCount)
	}
	for _, b := range catResp.Bindings {
		if b.Key == "ai" && (b.Enabled || !b.RequiresDownstream || b.DownstreamConfigured) {
			t.Fatalf("unexpected ai catalog entry: %+v", b)
		}
		if b.Key == "analytics_sql" && (!b.RequiresDownstream || !b.DownstreamConfigured || b.DownstreamProvider != "ClickHouse") {
			t.Fatalf("unexpected analytics_sql catalog entry: %+v", b)
		}
	}

	// Attempt to bind disabled `ai` binding -> PERMISSION_DENIED (7)
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.BindingService/UpdateWorkerBindings", map[string]any{
		"workerName": "api-gw",
		"bindings":   []map[string]any{{"name": "AI", "type": "ai"}},
	}, nil)
	if tr["grpc-status"] != "7" {
		t.Fatalf("expected PERMISSION_DENIED (7) for disabled binding, got %v", tr)
	}

	// Bind enabled kv_namespace -> OK
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.BindingService/UpdateWorkerBindings", map[string]any{
		"workerName": "api-gw",
		"bindings":   []map[string]any{{"name": "CACHE", "type": "kv_namespace", "namespaceId": "kv-main"}},
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("kv-main")) {
		t.Fatalf("UpdateWorkerBindings failed: %v %s", tr, string(data))
	}

	// --- 4. ResourceService ---
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ResourceService/PutKVValue", map[string]any{
		"namespaceId": "kv-main",
		"key":         "greeting",
		"value":       "hello-grpc",
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("PutKVValue failed: %v", tr)
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ResourceService/GetKVValue", map[string]any{
		"namespaceId": "kv-main",
		"key":         "greeting",
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("hello-grpc")) {
		t.Fatalf("GetKVValue failed: %v %s", tr, string(data))
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ResourceService/ConfigureR2Backing", map[string]any{
		"backing": map[string]any{
			"bucket":        "media-assets",
			"provider":      "s3",
			"backingBucket": "prod-s3-media",
			"region":        "us-east-1",
		},
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("prod-s3-media")) {
		t.Fatalf("ConfigureR2Backing failed: %v %s", tr, string(data))
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ResourceService/QueryD1", map[string]any{
		"databaseId": "db-1",
		"sql":        "SELECT 1",
	}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("QueryD1 failed: %v", tr)
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ResourceService/ListDurableObjects", map[string]any{}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("ListDurableObjects failed: %v", tr)
	}

	// --- 5. ClusterService ---
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ClusterService/GetClusters", map[string]any{}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("pop-us-east")) {
		t.Fatalf("GetClusters failed: %v %s", tr, string(data))
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ClusterService/GetLagMatrix", map[string]any{}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("GetLagMatrix failed: %v", tr)
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.ClusterService/GetAnycastStatus", map[string]any{}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("GetAnycastStatus failed: %v", tr)
	}

	// --- 6. PlatformService ---
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/UpdateBranding", map[string]any{
		"branding": map[string]any{
			"companyName": "Acme Cloud",
			"accentColor": "#2563eb",
		},
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("Acme Cloud")) {
		t.Fatalf("UpdateBranding failed: %v %s", tr, string(data))
	}
	_, data, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/CreateToken", map[string]any{
		"name":          "ci-token",
		"expiresInDays": 30,
	}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("wkd_pat_")) {
		t.Fatalf("CreateToken failed: %v %s", tr, string(data))
	}

	// Verify REST compatibility endpoints reflect the exact same live state!
	restReq := httptest.NewRequest(http.MethodGet, "/api/v1/bindings/catalog", nil)
	restRec := httptest.NewRecorder()
	srv.ServeHTTP(restRec, restReq)
	if restRec.Code != http.StatusOK || !bytes.Contains(restRec.Body.Bytes(), []byte(`"total_count":26`)) {
		t.Fatalf("REST /api/v1/bindings/catalog failed: code=%d body=%s", restRec.Code, restRec.Body.String())
	}
	restReq = httptest.NewRequest(http.MethodGet, "/api/v1/workers/api-gw/domains", nil)
	restRec = httptest.NewRecorder()
	srv.ServeHTTP(restRec, restReq)
	if restRec.Code != http.StatusOK || !bytes.Contains(restRec.Body.Bytes(), []byte("api.acme.example.com")) {
		t.Fatalf("REST /api/v1/workers/api-gw/domains failed: %s", restRec.Body.String())
	}
}

func TestGRPCWebAuthAndRBAC(t *testing.T) {
	srv, _ := newTestServer(t, "required")

	// 1. Public RPCs work WITHOUT auth even when AUTH_MODE=required
	_, data, tr := callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/GetBranding", map[string]any{}, nil)
	if tr["grpc-status"] != "0" || !bytes.Contains(data, []byte("Workerd Operator")) {
		t.Fatalf("public GetBranding failed: %v %s", tr, string(data))
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/GetAuthProviders", map[string]any{}, nil)
	if tr["grpc-status"] != "0" {
		t.Fatalf("public GetAuthProviders failed: %v", tr)
	}

	// 2. Protected RPC without credentials -> UNAUTHENTICATED (16)
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/ListWorkers", map[string]any{}, nil)
	if tr["grpc-status"] != "16" {
		t.Fatalf("expected UNAUTHENTICATED (16), got %v", tr)
	}

	// 3. Create viewer user & verify viewer can read but is denied mutations (PERMISSION_DENIED = 7)
	viewer, err := srv.Auth().CreateLocalUser("alice-viewer", "alice@workerd.local", "Alice", "pass123", auth.RoleViewer)
	if err != nil {
		t.Fatalf("create viewer: %v", err)
	}
	_, viewerPAT, err := srv.Auth().CreatePersonalToken(*viewer, "viewer-pat", 1)
	if err != nil {
		t.Fatalf("create viewer pat: %v", err)
	}
	viewerHdr := map[string]string{"Authorization": "Bearer " + viewerPAT}

	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/ListWorkers", map[string]any{}, viewerHdr)
	if tr["grpc-status"] != "0" {
		t.Fatalf("viewer should be able to ListWorkers, got %v", tr)
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.WorkerService/DeployWorker", map[string]any{
		"name": "blocked",
		"code": "export default {}",
	}, viewerHdr)
	if tr["grpc-status"] != "7" {
		t.Fatalf("viewer should be denied DeployWorker (7), got %v", tr)
	}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/UpdateBranding", map[string]any{
		"branding": map[string]any{"companyName": "Hack"},
	}, viewerHdr)
	if tr["grpc-status"] != "7" {
		t.Fatalf("viewer should be denied UpdateBranding (7), got %v", tr)
	}

	// 4. Admin token succeeds on admin RPC
	adminHdr := map[string]string{"Authorization": "Bearer test-admin-token"}
	_, _, tr = callGRPCWebJSON(t, srv, "/grpc/workerd.v1.PlatformService/UpdateBranding", map[string]any{
		"branding": map[string]any{"companyName": "Authorized Corp"},
	}, adminHdr)
	if tr["grpc-status"] != "0" {
		t.Fatalf("admin should succeed UpdateBranding, got %v", tr)
	}
}
