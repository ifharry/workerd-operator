package wrangler

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// --- Auth, User, Accounts, Memberships ---

func (h *Handler) handleTokenVerify(w http.ResponseWriter, r *http.Request) {
	tokID := "tok-workerd"
	if p := principalFromRequest(r); p != nil && p.TokenID != "" {
		tokID = p.TokenID
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"id":     tokID,
		"status": "active",
	}, nil)
}

func (h *Handler) handleGetUser(w http.ResponseWriter, r *http.Request) {
	uid := "usr-workerd"
	email := h.cfg.UserEmail
	if p := principalFromRequest(r); p != nil {
		if p.User.ID != "" {
			uid = p.User.ID
		}
		if p.User.Email != "" {
			email = p.User.Email
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"id":    uid,
		"email": email,
	}, nil)
}

func (h *Handler) handleListAccounts(w http.ResponseWriter, _ *http.Request) {
	accounts := []map[string]any{
		{
			"id":   h.cfg.AccountID,
			"name": h.cfg.AccountName,
		},
	}
	writeJSON(w, http.StatusOK, accounts, &ResultInfo{
		Page:       1,
		PerPage:    20,
		Count:      len(accounts),
		TotalCount: len(accounts),
	})
}

func (h *Handler) handleListMemberships(w http.ResponseWriter, _ *http.Request) {
	// CRITICAL: Must intersect cleanly with /accounts by account.id!
	memberships := []map[string]any{
		{
			"id": "mem-workerd-1",
			"account": map[string]any{
				"id":   h.cfg.AccountID,
				"name": h.cfg.AccountName,
			},
			"roles": []string{"Super Administrator - All Privileges"},
		},
	}
	writeJSON(w, http.StatusOK, memberships, &ResultInfo{
		Page:       1,
		PerPage:    20,
		Count:      len(memberships),
		TotalCount: len(memberships),
	})
}

// --- Subdomain ---

func (h *Handler) handleGetAccountSubdomain(w http.ResponseWriter, r *http.Request) {
	sub, err := h.store.GetSubdomain(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	if sub == "" {
		writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.subdomain_not_found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"subdomain": sub,
	}, nil)
}

func (h *Handler) handleSetAccountSubdomain(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Subdomain string `json:"subdomain"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Subdomain) == "" {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid subdomain body")
		return
	}
	if err := h.store.SetSubdomain(r.Context(), strings.TrimSpace(body.Subdomain)); err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"subdomain": strings.TrimSpace(body.Subdomain),
	}, nil)
}

// --- Services & Worker Info ---

func (h *Handler) handleGetService(w http.ResponseWriter, r *http.Request, scriptName string) {
	wk, err := h.store.GetWorker(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	created := wk.CreatedAt.UTC().Format(time.RFC3339Nano)
	modified := wk.UpdatedAt.UTC().Format(time.RFC3339Nano)
	tags := wk.Settings.Tags
	if tags == nil {
		tags = []string{}
	}
	flags := wk.CompatibilityFlags
	if flags == nil {
		flags = []string{}
	}
	limits := wk.Limits
	if limits == nil {
		limits = map[string]any{"cpu_ms": 50, "subrequests": 50}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"id": wk.Name,
		"default_environment": map[string]any{
			"environment": "production",
			"created_on":  created,
			"modified_on": modified,
			"script": map[string]any{
				"id":                  wk.Name,
				"tag":                 wk.Tag,
				"tags":                tags,
				"etag":                wk.ETag,
				"handlers":            []string{"fetch"},
				"created_on":          created,
				"modified_on":         modified,
				"migration_tag":       "",
				"usage_model":         nonEmptyStr(wk.UsageModel, "standard"),
				"limits":              limits,
				"compatibility_date":  nonEmptyStr(wk.CompatibilityDate, "2025-08-01"),
				"compatibility_flags": flags,
				"last_deployed_from":  "wrangler", // CRITICAL: avoids interactive overwrite prompt
			},
		},
		"created_on":  created,
		"modified_on": modified,
		"usage_model": nonEmptyStr(wk.UsageModel, "standard"),
		"environments": []map[string]any{
			{
				"environment": "production",
				"created_on":  created,
				"modified_on": modified,
			},
		},
	}, nil)
}

func (h *Handler) handleGetWorkerInfo(w http.ResponseWriter, r *http.Request, scriptName string) {
	wk, err := h.store.GetWorker(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	publicURL := wk.PublicURL
	if publicURL == "" {
		publicURL = h.cfg.WorkerPublicURL(wk.Name)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"id":   wk.Name,
		"name": wk.Name,
		"subdomain": map[string]any{
			"enabled":            wk.Subdomain.Enabled,
			"previews_enabled":   wk.Subdomain.PreviewsEnabled,
			"url":                publicURL, // Real cluster URL printed by `wrangler deploy`!
			"preview_url_suffix": h.cfg.WorkerPreviewSuffix(wk.Name),
		},
	}, nil)
}

func (h *Handler) handleListScripts(w http.ResponseWriter, r *http.Request) {
	workers, err := h.store.ListWorkers(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	items := make([]map[string]any, 0, len(workers))
	for _, wk := range workers {
		items = append(items, map[string]any{
			"id":                 wk.Name,
			"tag":                wk.Tag,
			"etag":               wk.ETag,
			"created_on":         wk.CreatedAt.UTC().Format(time.RFC3339Nano),
			"modified_on":        wk.UpdatedAt.UTC().Format(time.RFC3339Nano),
			"compatibility_date": wk.CompatibilityDate,
			"usage_model":        nonEmptyStr(wk.UsageModel, "standard"),
			"last_deployed_from": "wrangler",
		})
	}
	writeJSON(w, http.StatusOK, items, nil)
}

// --- Dual Deploy Paths ---

// Path A: First deploy / Service Worker / Draft Worker upload
func (h *Handler) handlePutScript(w http.ResponseWriter, r *http.Request, accountID, scriptName string) {
	authorEmail := h.cfg.UserEmail
	if p := principalFromRequest(r); p != nil && p.User.Email != "" {
		authorEmail = p.User.Email
	}
	uploadReq, err := parseWorkerUpload(r, accountID, scriptName, authorEmail)
	if err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
		return
	}
	wk, ver, _, err := h.store.PutWorkerScript(r.Context(), uploadReq)
	if err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeScriptValidation, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"id":              wk.Name,
		"tag":             wk.Tag,
		"etag":            ver.ETag,
		"deployment_id":   ver.ID,
		"startup_time_ms": ver.StartupTimeMs,
	}, nil)
}

// Path B Step 1: Subsequent ESM deploy version upload
func (h *Handler) handleCreateVersion(w http.ResponseWriter, r *http.Request, accountID, scriptName string) {
	authorEmail := h.cfg.UserEmail
	if p := principalFromRequest(r); p != nil && p.User.Email != "" {
		authorEmail = p.User.Email
	}
	uploadReq, err := parseWorkerUpload(r, accountID, scriptName, authorEmail)
	if err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
		return
	}
	ver, err := h.store.CreateVersion(r.Context(), scriptName, uploadReq)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeScriptValidation, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, formatAPIVersion(*ver), nil)
}

func (h *Handler) handleListVersions(w http.ResponseWriter, r *http.Request, scriptName string) {
	versions, err := h.store.ListVersions(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	items := make([]map[string]any, 0, len(versions))
	for _, v := range versions {
		items = append(items, formatAPIVersion(v))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"items": items,
	}, nil)
}

func (h *Handler) handleGetVersion(w http.ResponseWriter, r *http.Request, scriptName, versionID string) {
	ver, err := h.store.GetVersion(r.Context(), scriptName, versionID)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.version_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, formatAPIVersion(*ver), nil)
}

// Path B Step 2: Deployments list & create
func (h *Handler) handleListDeployments(w http.ResponseWriter, r *http.Request, scriptName string) {
	deps, err := h.store.ListDeployments(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	items := make([]map[string]any, 0, len(deps))
	for _, d := range deps {
		items = append(items, formatAPIDeployment(d))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"deployments": items,
	}, nil)
}

func (h *Handler) handleCreateDeployment(w http.ResponseWriter, r *http.Request, scriptName string) {
	var body struct {
		Strategy    string                    `json:"strategy"`
		Versions    []model.DeploymentVersion `json:"versions"`
		Annotations map[string]string         `json:"annotations"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid deployment JSON: "+err.Error())
		return
	}
	if len(body.Versions) == 0 {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "deployment must include at least one version")
		return
	}
	dep, err := h.store.CreateDeployment(r.Context(), scriptName, body.Strategy, body.Versions, body.Annotations, h.cfg.UserEmail)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, formatAPIDeployment(*dep), nil)
}

// Path B Step 3: Non-versioned script settings
func (h *Handler) handlePatchScriptSettings(w http.ResponseWriter, r *http.Request, scriptName string) {
	var body model.ScriptSettings
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid script-settings JSON")
		return
	}
	updated, err := h.store.UpdateScriptSettings(r.Context(), scriptName, body)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, updated, nil)
}

func (h *Handler) handleGetScriptSettings(w http.ResponseWriter, r *http.Request, scriptName string) {
	wk, err := h.store.GetWorker(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	bindings := make([]map[string]any, 0, len(wk.Bindings))
	for _, b := range wk.Bindings {
		bindings = append(bindings, b.ToWranglerJSON())
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"bindings":           bindings,
		"compatibility_date": wk.CompatibilityDate,
		"logpush":            wk.Settings.Logpush,
		"tail_consumers":     wk.Settings.TailConsumers,
		"observability":      wk.Settings.Observability,
		"tags":               wk.Settings.Tags,
	}, nil)
}

func (h *Handler) handleGetWorkerSubdomain(w http.ResponseWriter, r *http.Request, scriptName string) {
	wk, err := h.store.GetWorker(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusOK, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, wk.Subdomain, nil)
}

func (h *Handler) handleSetWorkerSubdomain(w http.ResponseWriter, r *http.Request, scriptName string) {
	var body struct {
		Enabled         bool  `json:"enabled"`
		PreviewsEnabled *bool `json:"previews_enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid subdomain settings JSON")
		return
	}
	previews := body.Enabled
	if body.PreviewsEnabled != nil {
		previews = *body.PreviewsEnabled
	}
	updated, err := h.store.UpdateWorkerSubdomain(r.Context(), scriptName, model.SubdomainSettings{
		Enabled:         body.Enabled,
		PreviewsEnabled: previews,
	})
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, updated, nil)
}

// --- Secrets ---

func (h *Handler) handleListSecrets(w http.ResponseWriter, r *http.Request, scriptName string) {
	names, err := h.store.ListSecrets(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	out := make([]map[string]any, 0, len(names))
	for _, n := range names {
		out = append(out, map[string]any{
			"name": n,
			"type": "secret_text",
		})
	}
	writeJSON(w, http.StatusOK, out, nil)
}

func (h *Handler) handlePutSecret(w http.ResponseWriter, r *http.Request, scriptName string) {
	var body struct {
		Name string `json:"name"`
		Text string `json:"text"`
		Type string `json:"type"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Name == "" {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid secret payload")
		return
	}
	if err := h.store.PutSecret(r.Context(), scriptName, body.Name, body.Text); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"name": body.Name,
		"type": nonEmptyStr(body.Type, "secret_text"),
	}, nil)
}

func (h *Handler) handleDeleteSecret(w http.ResponseWriter, r *http.Request, scriptName, rawKey string) {
	key, err := url.PathUnescape(rawKey)
	if err != nil {
		key = rawKey
	}
	if err := h.store.DeleteSecret(r.Context(), scriptName, key); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, nil, nil)
}

func (h *Handler) handlePatchSecretsBulk(w http.ResponseWriter, r *http.Request, scriptName string) {
	// RFC 7396 merge-patch: {"secrets": {"K1": {"name":"K1","text":"v1","type":"secret_text"}, "K2": null}}
	var body struct {
		Secrets map[string]*struct {
			Name string `json:"name"`
			Text string `json:"text"`
			Type string `json:"type"`
		} `json:"secrets"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid secrets-bulk payload")
		return
	}
	patch := make(map[string]*string, len(body.Secrets))
	for k, entry := range body.Secrets {
		if entry == nil {
			patch[k] = nil
		} else {
			key := nonEmptyStr(entry.Name, k)
			val := entry.Text
			patch[key] = &val
		}
	}
	if err := h.store.PatchSecretsBulk(r.Context(), scriptName, patch); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{}, nil)
}

// --- Delete, Prerequisites, R2, Schedules ---

func (h *Handler) handleGetReferences(w http.ResponseWriter, _ *http.Request, _ string) {
	writeJSON(w, http.StatusOK, map[string]any{
		"services": map[string]any{
			"incoming":       []any{},
			"outgoing":       []any{},
			"pages_function": false,
		},
		"durable_objects":    []any{},
		"dispatch_outbounds": []any{},
	}, nil)
}

func (h *Handler) handleDeleteWorker(w http.ResponseWriter, r *http.Request, scriptName string) {
	if err := h.store.DeleteWorker(r.Context(), scriptName); err != nil && !errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, nil, nil)
}

func (h *Handler) handleGetR2Bucket(w http.ResponseWriter, _ *http.Request, bucketName string) {
	if bucketName == "" {
		writeError(w, http.StatusNotFound, ErrCodeR2BucketNotFound, "r2 bucket not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"name":          bucketName,
		"creation_date": time.Now().UTC().Format(time.RFC3339),
	}, nil)
}

func (h *Handler) handleGetSchedules(w http.ResponseWriter, r *http.Request, scriptName string) {
	wk, err := h.store.GetWorker(r.Context(), scriptName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	schedules := wk.Schedules
	if schedules == nil {
		schedules = []model.Schedule{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"schedules": schedules}, nil)
}

func (h *Handler) handlePutSchedules(w http.ResponseWriter, r *http.Request, scriptName string) {
	var schedules []model.Schedule
	if err := json.NewDecoder(r.Body).Decode(&schedules); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid schedules JSON")
		return
	}
	updated, err := h.store.UpdateSchedules(r.Context(), scriptName, schedules)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"schedules": updated}, nil)
}

// --- Tails ---

func (h *Handler) handleCreateTail(w http.ResponseWriter, r *http.Request, accountID, scriptName string) {
	if _, err := h.store.GetWorker(r.Context(), scriptName); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "workers.api.error.script_not_found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}

	var body struct {
		Filters []map[string]any `json:"filters"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)

	now := time.Now().UTC()
	tailID := "tail-" + store.NewUUID()
	sess := model.TailSession{
		ID:         tailID,
		WorkerName: scriptName,
		AccountID:  accountID,
		Filters:    body.Filters,
		CreatedAt:  now,
		ExpiresAt:  now.Add(1 * time.Hour),
	}
	if _, err := h.store.CreateTailSession(r.Context(), sess); err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}

	scheme := "ws"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "wss"
	}
	host := r.Host
	if host == "" {
		if u, err := url.Parse(h.cfg.PublicBaseURL); err == nil && u.Host != "" {
			host = u.Host
		} else {
			host = "127.0.0.1:8787"
		}
	}
	wsURL := scheme + "://" + host + "/ws/tail/" + tailID

	writeJSON(w, http.StatusOK, map[string]any{
		"id":         tailID,
		"url":        wsURL,
		"expires_at": sess.ExpiresAt.Format(time.RFC3339),
	}, nil)
}

func (h *Handler) handleDeleteTail(w http.ResponseWriter, r *http.Request, _ string, tailID string) {
	_ = h.store.DeleteTailSession(r.Context(), tailID)
	writeJSON(w, http.StatusOK, nil, nil)
}

// --- Formatters ---

func formatAPIVersion(v model.WorkerVersion) map[string]any {
	bindings := make([]map[string]any, 0, len(v.Bindings))
	for _, b := range v.Bindings {
		bindings = append(bindings, b.ToWranglerJSON())
	}
	flags := v.CompatibilityFlags
	if flags == nil {
		flags = []string{}
	}
	limits := v.Limits
	if limits == nil {
		limits = map[string]any{}
	}
	annotations := v.Annotations
	if annotations == nil {
		annotations = map[string]string{}
	}
	return map[string]any{
		"id":     v.ID,
		"number": v.Number,
		"metadata": map[string]any{
			"created_on":   v.CreatedOn.UTC().Format(time.RFC3339Nano),
			"modified_on":  v.ModifiedOn.UTC().Format(time.RFC3339Nano),
			"source":       nonEmptyStr(v.Source, "wrangler"),
			"author_id":    nonEmptyStr(v.AuthorID, "usr-workerd"),
			"author_email": v.AuthorEmail,
			"has_preview":  true,
		},
		"annotations": annotations,
		"resources": map[string]any{
			"bindings": bindings,
			"script": map[string]any{
				"etag":               v.ETag,
				"handlers":           []string{"fetch"},
				"last_deployed_from": "wrangler",
			},
			"script_runtime": map[string]any{
				"compatibility_date":  nonEmptyStr(v.CompatibilityDate, "2025-08-01"),
				"compatibility_flags": flags,
				"usage_model":         nonEmptyStr(v.UsageModel, "standard"),
				"limits":              limits,
			},
		},
		"startup_time_ms": v.StartupTimeMs,
	}
}

func formatAPIDeployment(d model.WorkerDeployment) map[string]any {
	annotations := d.Annotations
	if annotations == nil {
		annotations = map[string]string{}
	}
	return map[string]any{
		"id":           d.ID,
		"source":       nonEmptyStr(d.Source, "wrangler"),
		"strategy":     nonEmptyStr(d.Strategy, "percentage"),
		"author_email": d.AuthorEmail,
		"annotations":  annotations,
		"created_on":   d.CreatedOn.UTC().Format(time.RFC3339Nano),
		"versions":     d.Versions,
	}
}

func nonEmptyStr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}
