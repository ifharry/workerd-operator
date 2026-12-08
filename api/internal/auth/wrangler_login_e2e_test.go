package auth_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// TestRealWranglerLoginWhoamiDeployLogoutE2E exercises the real wrangler@4 CLI
// end-to-end against workerd-api with ZERO CLOUDFLARE_API_TOKEN set:
// wrangler login (OAuth2 + PKCE S256) -> wrangler whoami -> wrangler deploy -> wrangler logout.
func TestRealWranglerLoginWhoamiDeployLogoutE2E(t *testing.T) {
	wranglerBin := "/tmp/wrangler-re/node_modules/.bin/wrangler"
	if _, err := os.Stat(wranglerBin); err != nil {
		t.Skip("real wrangler binary not present at " + wranglerBin)
	}

	cfg := config.Config{
		Port:                  8787,
		APIToken:              "unused-static-token",
		AccountID:             "default",
		AccountName:           "workerd-operator",
		UserEmail:             "dev@workerd.local",
		Subdomain:             "k8s-local",
		PublicDomain:          "workers.oauth.local",
		BackendMode:           "memory",
		AuthMode:              "required",
		AuthAdminUser:         "alice",
		AuthAdminEmail:        "alice@corp.example",
		AuthAdminPassword:     "AlicePassword!2026",
		AuthSessionSecret:     "e2e-oauth-secret-key",
		OAuthAllowedClientIDs: config.DefaultWranglerClientIDs,
	}
	st := store.NewMemoryStore(cfg, nil)
	ts := httptest.NewServer(server.New(cfg, st, nil))
	defer ts.Close()

	workRoot := t.TempDir()
	fakeHome := filepath.Join(workRoot, "home")
	workerDir := filepath.Join(workRoot, "worker")
	_ = os.MkdirAll(fakeHome, 0o755)
	_ = os.MkdirAll(workerDir, 0o755)
	_ = os.WriteFile(filepath.Join(workerDir, "index.js"), []byte(`export default { fetch() { return new Response("ok"); } };`), 0o644)
	_ = os.WriteFile(filepath.Join(workerDir, "wrangler.toml"), []byte("name = \"oauth-go-e2e\"\nmain = \"index.js\"\ncompatibility_date = \"2026-01-01\"\n"), 0o644)

	// Strip all Cloudflare static credentials from environment
	var env []string
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "CLOUDFLARE_") || strings.HasPrefix(kv, "CF_") || strings.HasPrefix(kv, "WRANGLER_") {
			continue
		}
		env = append(env, kv)
	}
	hostPort := strings.TrimPrefix(ts.URL, "http://")
	env = append(env,
		"HOME="+fakeHome,
		"XDG_CONFIG_HOME="+filepath.Join(fakeHome, ".config"),
		"CLOUDFLARE_API_BASE_URL="+ts.URL+"/client/v4",
		"WRANGLER_AUTH_DOMAIN="+hostPort,
		"WRANGLER_AUTH_URL="+ts.URL+"/oauth2/auth",
		"WRANGLER_TOKEN_URL="+ts.URL+"/oauth2/token",
		"WRANGLER_REVOKE_URL="+ts.URL+"/oauth2/revoke",
		"WRANGLER_SEND_METRICS=false",
	)

	// 1. wrangler login --browser=false
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	loginCmd := exec.CommandContext(ctx, wranglerBin, "login", "--browser=false")
	loginCmd.Dir = workerDir
	loginCmd.Env = env
	stdoutPipe, err := loginCmd.StdoutPipe()
	if err != nil {
		t.Fatalf("stdout pipe: %v", err)
	}
	loginCmd.Stderr = loginCmd.Stdout
	if err := loginCmd.Start(); err != nil {
		t.Fatalf("start wrangler login: %v", err)
	}

	urlRe := regexp.MustCompile(`http://127\.0\.0\.1:\d+/oauth2/auth\?[^\s]+`)
	approved := false
	sc := bufio.NewScanner(stdoutPipe)
	var loginOut strings.Builder
	for sc.Scan() {
		line := sc.Text()
		loginOut.WriteString(line + "\n")
		if !approved {
			if authURL := urlRe.FindString(line); authURL != "" {
				approved = true
				go func(u string) {
					req, _ := http.NewRequest("GET", u, nil)
					req.Header.Set("Accept", "application/json")
					r1, err := http.DefaultClient.Do(req)
					if err != nil {
						return
					}
					var meta struct {
						RequestID string `json:"request_id"`
					}
					_ = json.NewDecoder(r1.Body).Decode(&meta)
					r1.Body.Close()

					body, _ := json.Marshal(map[string]string{
						"request_id": meta.RequestID,
						"action":     "approve",
						"username":   "alice",
						"password":   "AlicePassword!2026",
					})
					r2, err := http.Post(ts.URL+"/oauth2/consent", "application/json", bytes.NewReader(body))
					if err != nil {
						return
					}
					var cOut struct {
						RedirectURL string `json:"redirect_url"`
					}
					_ = json.NewDecoder(r2.Body).Decode(&cOut)
					r2.Body.Close()

					noRedir := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
					r3, err := noRedir.Get(cOut.RedirectURL)
					if err == nil {
						r3.Body.Close()
					}
				}(authURL)
			}
		}
	}
	if err := loginCmd.Wait(); err != nil {
		t.Fatalf("wrangler login failed: %v\noutput:\n%s", err, loginOut.String())
	}

	run := func(args ...string) string {
		cmd := exec.CommandContext(ctx, wranglerBin, args...)
		cmd.Dir = workerDir
		cmd.Env = env
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("wrangler %v failed: %v\n%s", args, err, string(out))
		}
		return string(out)
	}

	// 2. wrangler whoami (tokenless OAuth!)
	whoOut := run("whoami")
	if !strings.Contains(whoOut, "OAuth Token") || !strings.Contains(whoOut, "alice@corp.example") {
		t.Fatalf("unexpected whoami output:\n%s", whoOut)
	}

	// 3. wrangler deploy (tokenless OAuth!)
	depOut := run("deploy")
	if !strings.Contains(depOut, "oauth-go-e2e.workers.oauth.local") {
		t.Fatalf("unexpected deploy output:\n%s", depOut)
	}

	// 4. wrangler logout
	outLogout := run("logout")
	if !strings.Contains(outLogout, "Successfully logged out") {
		t.Fatalf("unexpected logout output:\n%s", outLogout)
	}
}
