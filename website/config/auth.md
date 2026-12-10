# Authentication & Enterprise SSO

`workerd-operator` provides unified authentication and RBAC across the **Web UI**, **gRPC-Web Management API (`/grpc/*`)**, **REST API (`/api/v1/*`)**, and **Wrangler v4 CLI (`/client/v4/*` & `/oauth2/*`)**.

Supported authentication methods:
1. **Local Users & RBAC** (PBKDF2-HMAC-SHA256 with 100k iterations, random 16-byte salt, signed `HttpOnly` cookie `workerd_session`)
2. **Personal Access Tokens (PATs)** (`wkd_pat_...` tokens for CI/CD and automation)
3. **Tokenless `wrangler login` / `wrangler logout`** (OAuth 2.0 + PKCE S256)
4. **OIDC / OAuth 2.0 SSO** (Okta, Microsoft Entra ID, Keycloak, Auth0, Google Workspace — live JWKS RS256/ES256 verification + group mapping)
5. **SAML 2.0 Service Provider** (Okta, Entra ID, or any SAML 2.0 IdP — Exclusive C14N + XMLDSig X.509 signature verification + SP metadata XML)

---

## 1. Auth Modes & RBAC Roles

Control enforcement via `AUTH_MODE` (or Helm `auth.mode`):

| Mode | Behavior |
| --- | --- |
| `disabled` | Auth checks bypassed (local testing only) |
| `optional` | Default for local dev; accepts session cookies or Bearer tokens when supplied |
| `required` | Enforces authentication on all Web UI, gRPC-Web, REST, and Wrangler endpoints (except public branding/login/SSO/OAuth entrypoints) |

### Built-In Roles

| Role | Permissions |
| --- | --- |
| **`admin`** | Full platform control: manage users, update branding, trigger POP sync/failover, configure R2 backing buckets, manage custom bindings, deploy Workers, and manage secrets |
| **`developer`** | Deploy/update/delete Workers, manage secrets, custom domains/routes, crons, custom bindings, invoke playground, stream logs, and manage own PATs |
| **`viewer`** | Read-only access to Workers, metrics, bindings catalog, clusters/lag matrix, and logs (mutating calls return `PERMISSION_DENIED`) |

---

## 2. Bootstrap Admin & Local Users

Configure via Helm:

```yaml
auth:
  mode: "required"
  adminUser: "admin"
  adminEmail: "admin@example.com"
  adminPassword: "change-me-strong-password"
  apiToken: "wkd_ci_admin_token"
```

Or via environment variables on `workerd-api`:

```bash
export AUTH_MODE="required"
export AUTH_ADMIN_USER="admin"
export AUTH_ADMIN_EMAIL="admin@example.com"
export AUTH_ADMIN_PASSWORD="change-me-strong-password"
export AUTH_SESSION_SECRET="$(openssl rand -hex 32)"
export API_TOKEN="wkd_ci_admin_token"
```

Manage users from the Web UI (**User Menu → Account & Access → Users**) or via `PlatformService/{ListUsers,CreateUser,UpdateUser,DeleteUser}`.

---

## 3. Personal Access Tokens (PATs)

Signed-in users can create scoped Personal Access Tokens in **Web UI → Account & Access → Personal Access Tokens** (or via `PlatformService/CreateToken` / `POST /api/v1/auth/tokens`).

The plaintext secret (`wkd_pat_...`) is returned once on creation and can be passed directly to Wrangler or `curl`:

```bash
export CLOUDFLARE_API_BASE_URL="https://edge.example.com/client/v4"
export CLOUDFLARE_API_TOKEN="wkd_pat_..."
export CLOUDFLARE_ACCOUNT_ID="default"

npx wrangler deploy
```

---

## 4. Tokenless `wrangler login` (OAuth 2.0 + PKCE)

`workerd-api` implements `/oauth2/auth`, `/oauth2/consent`, `/oauth2/token`, and `/oauth2/revoke` with:
- Single-use authorization codes (5-minute TTL)
- Strict PKCE S256 verification (`base64url_nopad(sha256(code_verifier)) == code_challenge`)
- Refresh token rotation (`wkd_oa_...` access tokens + `wkd_rt_...` refresh tokens)
- Full token revocation on `wrangler logout`

```bash
export CLOUDFLARE_API_BASE_URL="https://edge.example.com/client/v4"
export WRANGLER_AUTH_URL="https://edge.example.com/oauth2/auth"
export WRANGLER_TOKEN_URL="https://edge.example.com/oauth2/token"
export WRANGLER_REVOKE_URL="https://edge.example.com/oauth2/revoke"
export WRANGLER_SEND_METRICS=false

npx wrangler login
npx wrangler whoami
npx wrangler logout
```

---

## 5. Okta & Generic OIDC SSO

1. Create an **OIDC Web Application** in Okta (or Entra ID, Keycloak, Auth0, Google Workspace).
2. Set the **Sign-in redirect URI** to:
   ```text
   https://<your-domain>/auth/oidc/callback
   ```
3. Configure Helm (`auth.oidc.*`) or environment variables:

::: code-group
```yaml [Helm values.yaml]
auth:
  mode: "required"
  oidc:
    enabled: true
    name: "Okta"
    oktaDomain: "your-org.okta.com"      # Shortcut for https://your-org.okta.com/oauth2/default
    # Or set issuerURL directly for generic OIDC providers:
    # issuerURL: "https://keycloak.example.com/realms/platform"
    clientID: "0oa..."
    clientSecret: "..."
    redirectURL: "https://edge.example.com/auth/oidc/callback"
    scopes: "openid profile email groups"
    groupsClaim: "groups"
    adminGroups: "workerd-admins"
    devGroups: "workerd-devs"
```

```bash [Environment Variables]
export OIDC_ENABLED=true
export OIDC_NAME="Okta"
export AUTH_OKTA_DOMAIN="your-org.okta.com"   # or OIDC_ISSUER_URL
export OIDC_CLIENT_ID="0oa..."
export OIDC_CLIENT_SECRET="..."
export OIDC_REDIRECT_URL="https://edge.example.com/auth/oidc/callback"
export OIDC_SCOPES="openid profile email groups"
export OIDC_GROUPS_CLAIM="groups"
export OIDC_ADMIN_GROUPS="workerd-admins"
export OIDC_DEV_GROUPS="workerd-devs"
```
:::

On callback, `workerd-api` discovers `.well-known/openid-configuration`, verifies the RS256/ES256 ID token against live JWKS (`iss`, `aud`, `exp`, `nonce`, and PKCE S256), and maps `groupsClaim` values to `admin`, `developer`, or `viewer`.

---

## 6. SAML 2.0 Service Provider

`workerd-api` includes a zero-dependency SAML 2.0 SP supporting Exclusive C14N + XMLDSig (`rsa-sha256`, `rsa-sha1`, `ecdsa-sha256`) signature verification against the IdP's X.509 certificate, plus `NotBefore`, `NotOnOrAfter`, `Audience`, and `InResponseTo` checks.

1. Download SP Metadata XML from `https://<your-domain>/auth/saml/metadata`.
2. In your SAML 2.0 IdP (Okta, Microsoft Entra ID, etc.):
   - **ACS URL (Single Sign-On URL):** `https://<your-domain>/auth/saml/acs`
   - **SP Entity ID (Audience URI):** `https://<your-domain>/auth/saml/metadata`
   - **Name ID Format:** `EmailAddress`
   - **Group Attribute Statement:** `groups`
3. Configure Helm (`auth.saml.*`) or environment variables:

::: code-group
```yaml [Helm values.yaml]
auth:
  mode: "required"
  saml:
    enabled: true
    name: "Okta SAML"
    entityID: "https://edge.example.com/auth/saml/metadata"
    acsURL: "https://edge.example.com/auth/saml/acs"
    idpSSOURL: "https://your-org.okta.com/app/your-app/sso/saml"
    idpCertPEM: |
      -----BEGIN CERTIFICATE-----
      ...
      -----END CERTIFICATE-----
    groupsAttr: "groups"
    adminGroups: "workerd-admins"
    devGroups: "workerd-devs"
```

```bash [Environment Variables]
export SAML_ENABLED=true
export SAML_NAME="Okta SAML"
export SAML_ENTITY_ID="https://edge.example.com/auth/saml/metadata"
export SAML_ACS_URL="https://edge.example.com/auth/saml/acs"
export SAML_IDP_SSO_URL="https://your-org.okta.com/app/your-app/sso/saml"
export SAML_IDP_CERT_PEM="$(cat okta-idp-cert.pem)"
export SAML_GROUPS_ATTR="groups"
export SAML_ADMIN_GROUPS="workerd-admins"
export SAML_DEV_GROUPS="workerd-devs"
```
:::
