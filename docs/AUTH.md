# Authentication & SSO Guide (`workerd-operator`)

`workerd-operator` provides unified authentication across the **Web UI**, **REST API (`/api/v1/*`)**, and **`wrangler login` (OAuth 2.0 + PKCE)** with support for:

1. **Local Users & Personal Access Tokens (PATs)** — built-in scrypt/PBKDF2 password hashing and `admin` / `developer` / `viewer` roles.
2. **`wrangler login` & `wrangler logout` (OAuth 2.0 + PKCE S256)** — standard browser login + consent flow wired directly to your cluster's auth providers.
3. **OIDC / OAuth2 SSO** — Okta, Microsoft Entra ID, Keycloak, Auth0, Google Workspace (with `.well-known/openid-configuration` discovery, PKCE, and group-to-role mapping).
4. **SAML 2.0 Service Provider** — Okta, Entra ID, or any SAML 2.0 IdP with X.509 XML Digital Signature verification and SP Metadata XML (`/auth/saml/metadata`).

---

## 1. Enabling Auth & Bootstrap Admin

```bash
# Enable session authentication for the Web UI & API
export AUTH_ENABLED=true
export AUTH_ADMIN_USER=admin
export AUTH_ADMIN_EMAIL=admin@example.com
export AUTH_ADMIN_PASSWORD="change-me-strong-password"

# Static CI/automation Bearer token (optional; always accepted as admin)
export API_TOKEN="wkd_ci_token_..."
```

In Helm (`deploy/helm/workerd-operator/values.yaml`):

```yaml
auth:
  enabled: true
  adminUser: admin
  adminEmail: admin@example.com
  adminPassword: "change-me-strong-password"
  apiToken: "wkd_ci_token"
```

### Roles

| Role | Capabilities |
| --- | --- |
| `admin` | Full access: manage users, SSO settings, POP federation/failover, custom bindings, workers, secrets, and logs. |
| `developer` | Deploy/update/delete workers, manage secrets & custom bindings, invoke playground, stream logs, manage own PATs. |
| `viewer` | Read-only access to dashboard, workers, bindings, POP status, and logs. |

---

## 2. Using `wrangler login` & `wrangler logout`

Point `wrangler` at your `workerd-api` OAuth endpoints (works over both `http://` and `https://`):

```bash
export CLOUDFLARE_API_BASE_URL="https://workers.example.com/client/v4"
export WRANGLER_AUTH_URL="https://workers.example.com/oauth2/auth"
export WRANGLER_TOKEN_URL="https://workers.example.com/oauth2/token"
export WRANGLER_REVOKE_URL="https://workers.example.com/oauth2/revoke"
export WRANGLER_SEND_METRICS=false

# Opens your browser to workerd-operator's login (local / Okta OIDC / SAML) + consent screen
npx wrangler login

# Wrangler stores the OAuth access + refresh token locally and refreshes automatically
npx wrangler whoami
npx wrangler deploy

# Revokes the refresh & access token on the server and clears local credentials
npx wrangler logout
```

---

## 3. Configuring Okta / Generic OIDC (OAuth2 + Discovery)

1. In Okta Admin Console -> **Applications** -> **Create App Integration** -> **OIDC - OpenID Connect** -> **Web Application**.
2. Set **Sign-in redirect URI**: `https://workers.example.com/auth/oidc/callback`
3. Configure `workerd-api` environment variables (or Helm `auth.oidc.*`):

```bash
export OIDC_ENABLED=true
export OIDC_NAME="Okta"
export OIDC_ISSUER_URL="https://your-org.okta.com/oauth2/default"
export OIDC_CLIENT_ID="0oa..."
export OIDC_CLIENT_SECRET="..."
export OIDC_REDIRECT_URL="https://workers.example.com/auth/oidc/callback"
export OIDC_SCOPES="openid profile email groups"
export OIDC_GROUPS_CLAIM="groups"
export OIDC_ADMIN_GROUPS="workerd-admins"
export OIDC_DEV_GROUPS="workerd-developers"
```

Users clicking **"Sign in with Okta"** on the Web UI or `wrangler login` screen are redirected to Okta with PKCE S256 + `state` + `nonce`, verified on callback, and mapped to `admin`, `developer`, or `viewer` automatically based on their `groups` claim!

---

## 4. Configuring SAML 2.0 (Okta / Microsoft Entra ID / Generic IdP)

1. Download or link SP Metadata from `https://workers.example.com/auth/saml/metadata`.
2. In your SAML 2.0 IdP (e.g., Okta SAML App):
   - **Single sign-on URL (ACS URL):** `https://workers.example.com/auth/saml/acs`
   - **Audience URI (SP Entity ID):** `https://workers.example.com/auth/saml/metadata`
   - **Name ID format:** `EmailAddress`
   - **Group Attribute Statements:** `groups` (matchesregex `.*`)
3. Export the IdP's SSO URL and X.509 signing certificate PEM into `workerd-api`:

```bash
export SAML_ENABLED=true
export SAML_NAME="Okta SAML"
export SAML_ENTITY_ID="https://workers.example.com/auth/saml/metadata"
export SAML_ACS_URL="https://workers.example.com/auth/saml/acs"
export SAML_IDP_SSO_URL="https://your-org.okta.com/app/your-app/sso/saml"
export SAML_IDP_CERT_PEM="$(cat okta-idp-cert.pem)"
export SAML_GROUPS_ATTR="groups"
export SAML_ADMIN_GROUPS="workerd-admins"
export SAML_DEV_GROUPS="workerd-developers"
```

Every `SAMLResponse` posted to `/auth/saml/acs` has its XML Digital Signature verified against `SAML_IDP_CERT_PEM`, along with `NotBefore`/`NotOnOrAfter` and `Audience` checks, before issuing an `HttpOnly` session cookie.

---

## 5. Personal Access Tokens (PATs) for CI/CD

Signed-in users can create scoped Personal Access Tokens in **Web UI -> Auth & Access -> Personal Access Tokens** (or `POST /api/v1/auth/tokens`). Pass the generated `wkd_pat_...` token via `CLOUDFLARE_API_TOKEN` for headless CI deploys with `wrangler deploy`.
