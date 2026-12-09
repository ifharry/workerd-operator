# White-Label Company Branding Guide

`workerd-operator` is fully white-labelable so you can present your organization's own **logo, company name, tagline, accent color, favicon, and primary domain** across:
- Top navigation bar & sidebar (built with Cloudflare Kumo Design System)
- Login screen (local users, Okta/OIDC, SAML 2.0)
- `wrangler login` OAuth 2.0 + PKCE Consent screen (`/oauth/consent`)
- Browser tab `document.title` and favicon

Branding is served from the public endpoint `GET /api/v1/branding` (accessible even when `AUTH_MODE=required` so unauthenticated login and OAuth consent pages always display your company identity).

---

## 1. Branding Fields

| JSON Field | Env Var | Helm Value | Default |
| --- | --- | --- | --- |
| `company_name` | `BRAND_NAME` | `branding.companyName` | `"Workerd Cloud"` |
| `tagline` | `BRAND_TAGLINE` | `branding.tagline` | `"Self-Hosted Cloudflare Workers Platform"` |
| `logo_url` | `BRAND_LOGO_URL` | `branding.logoURL` | `""` (renders built-in SVG emblem) |
| `logo_dark_url` | `BRAND_LOGO_DARK_URL` | `branding.logoDarkURL` | `""` (falls back to `logo_url`) |
| `favicon_url` | `BRAND_FAVICON_URL` | `branding.faviconURL` | `""` |
| `primary_domain` | `BRAND_DOMAIN` | `branding.primaryDomain` | `"edge.workerd.local"` |
| `accent_color` | `BRAND_ACCENT_COLOR` | `branding.accentColor` | `"#F6821F"` |
| `support_url` | `BRAND_SUPPORT_URL` | `branding.supportURL` | `""` |

---

## 2. Configure via Helm (Kubernetes)

Set `branding.*` in your Helm values file (or pass `--set`):

```yaml
branding:
  companyName: "Acme Edge Cloud"
  tagline: "Global Serverless Workers Platform"
  logoURL: "https://cdn.acme.example.com/brand/logo-light.svg"
  logoDarkURL: "https://cdn.acme.example.com/brand/logo-dark.svg"
  faviconURL: "https://cdn.acme.example.com/brand/favicon.ico"
  primaryDomain: "edge.acme.example.com"
  accentColor: "#2563EB"
  supportURL: "https://status.acme.example.com"
```

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f my-branding-values.yaml
```

---

## 3. Configure via Environment Variables (Docker Compose / Local)

Pass `BRAND_*` variables before running `make east-west-up`:

```bash
BRAND_NAME="Acme Edge Cloud" \
BRAND_TAGLINE="Global East + West Workers" \
BRAND_LOGO_URL="https://cdn.acme.example.com/logo.svg" \
BRAND_DOMAIN="edge.acme.example.com" \
BRAND_ACCENT_COLOR="#2563EB" \
make east-west-up
```

---

## 4. Live Customization in the Web UI (No Restart Required)

1. Open the Web UI (`http://localhost:8787/`) and click **Branding** / **Settings** in the top navigation bar.
2. Edit **Company Name**, **Tagline**, **Primary Domain**, and **Accent Color**.
3. Either **paste a Logo URL** (light & dark variants) OR **upload a PNG/SVG logo file** directly (encoded as a data URI up to 512 KiB) with instant live preview.
4. Click **Save Branding** — changes take effect immediately via `PUT /api/v1/branding`!

---

## 5. REST API (`GET` / `PUT /api/v1/branding`)

```bash
# Read current branding (public — no auth required):
curl -s http://localhost:8787/api/v1/branding | jq

# Update branding at runtime (requires admin role when AUTH_MODE=required):
curl -X PUT http://localhost:8787/api/v1/branding \
  -H "Authorization: Bearer dev-token" \
  -H "Content-Type: application/json" \
  -d '{
    "company_name": "Acme Edge Cloud",
    "tagline": "Enterprise Global Workers",
    "primary_domain": "edge.acme.example.com",
    "accent_color": "#2563EB",
    "logo_url": "data:image/svg+xml;base64,..."
  }'
```

> **Validation:** Data URI logos (`data:image/...`) are validated to be `<= 512 KiB`. When `AUTH_MODE=required`, `PUT /api/v1/branding` enforces the `admin` role.
