# White-Label Branding

Customize `workerd-operator` with your organization's logo, dark-mode logo, favicon, company name, tagline, accent color, primary domain, and support link across:
- The Web UI sidebar and browser tab (`document.title` and favicon)
- The Login screen (local, Okta/OIDC, and SAML 2.0)
- The `wrangler login` OAuth 2.0 + PKCE consent screen (`/oauth/consent`)

Branding is served from the public `PlatformService/GetBranding` gRPC-Web RPC and `GET /api/v1/branding` endpoint (accessible without authentication even when `AUTH_MODE=required`, so unauthenticated login and OAuth consent pages always display your company identity).

---

## Branding Fields Reference

| gRPC-Web (`camelCase`) | REST JSON (`snake_case`) | Env Var | Helm Value | Default |
| --- | --- | --- | --- | --- |
| `companyName` | `company_name` | `BRAND_NAME` | `branding.companyName` | `"Workerd Cloud"` (Helm) / `"Workerd Operator"` (env) |
| `tagline` | `tagline` | `BRAND_TAGLINE` | `branding.tagline` | `"Self-Hosted Cloudflare Workers Platform"` |
| `logoUrl` | `logo_url` | `BRAND_LOGO_URL` | `branding.logoURL` | `""` (built-in SVG emblem) |
| `logoDarkUrl` | `logo_dark_url` | `BRAND_LOGO_DARK_URL` | `branding.logoDarkURL` | `""` (falls back to `logoURL`) |
| `faviconUrl` | `favicon_url` | `BRAND_FAVICON_URL` | `branding.faviconURL` | `""` |
| `primaryDomain` | `primary_domain` | `BRAND_DOMAIN` | `branding.primaryDomain` | `"edge.workerd.local"` |
| `accentColor` | `accent_color` | `BRAND_ACCENT_COLOR` | `branding.accentColor` | `"#F6821F"` |
| `supportUrl` | `support_url` | `BRAND_SUPPORT_URL` | `branding.supportURL` | `""` |

---

## 1. Configure via Helm

```yaml
# branding-values.yaml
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
  -f branding-values.yaml
```

---

## 2. Configure via Environment Variables (Local / Docker Compose)

```bash
BRAND_NAME="Acme Edge Cloud" \
BRAND_TAGLINE="Global East + West Workers" \
BRAND_LOGO_URL="https://cdn.acme.example.com/logo-light.svg" \
BRAND_LOGO_DARK_URL="https://cdn.acme.example.com/logo-dark.svg" \
BRAND_DOMAIN="edge.acme.example.com" \
BRAND_ACCENT_COLOR="#2563EB" \
make east-west-up
```

---

## 3. Live Customization in the Web UI (Zero Restart)

1. Open the Web UI and select **Branding Settings** from the sidebar or user menu.
2. Update **Company Name**, **Tagline**, **Primary Domain**, **Support URL**, and **Accent Color**.
3. Either paste **Light / Dark Logo URLs** or upload a **PNG/SVG file directly** (encoded as a `data:image/...` URI up to `512 KiB`) with instant live preview.
4. Click **Save Branding** — changes take effect immediately via `PlatformService/UpdateBranding`.

---

## 4. Programmatic API Updates

Updates require the **`admin`** role when `AUTH_MODE=required`. Logo data URIs are validated to be `<= 512 KiB`, unsafe schemes (`javascript:`, non-image `data:`) are rejected, and accent colors must be valid hex (`#RGB`, `#RRGGBB`, or `#RRGGBBAA`).

::: code-group
```bash [gRPC-Web (Connect JSON)]
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.PlatformService/UpdateBranding \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "branding": {
      "companyName": "Acme Edge Cloud",
      "tagline": "Enterprise Global Workers",
      "primaryDomain": "edge.acme.example.com",
      "accentColor": "#2563EB"
    }
  }'
```

```bash [REST API]
curl -sS -X PUT http://localhost:8787/api/v1/branding \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "company_name": "Acme Edge Cloud",
    "tagline": "Enterprise Global Workers",
    "primary_domain": "edge.acme.example.com",
    "accent_color": "#2563EB"
  }'
```
:::
