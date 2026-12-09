# MCP connections (June gateway)

All MCP servers reach the agents (Claude Code, Codex, T3 Code, Hermes) through
**one gateway: June** at `https://www.dearjune.ai/api/mcp`. Do not wire
individual MCP servers into client configs; connect the service in June once
and it is available to every agent and to June's own loop.

Design and status: `nicoolai/.plans/2026-10-01-june-mcp-gateway.md`.
Cutover state (2026-10-02): the June endpoint ships in the PR "June as the one
MCP gateway" (#551). Until that PR is deployed, `https://executor.sh/nicolai-schmid/mcp`
(Executor Cloud) is still the live gateway; it is closed once every client below
is moved.

## Client setup

Auth is OAuth against June's WorkOS AuthKit (Dynamic Client Registration and
Client ID Metadata Documents are enabled in the dearJune Production
environment; the resource indicator is `https://www.dearjune.ai/api/mcp`).

```sh
# Claude Code
claude mcp add --transport http june https://www.dearjune.ai/api/mcp -s user
# Codex
codex mcp add june --url https://www.dearjune.ai/api/mcp
codex mcp login june
```

Codex: set `tool_timeout_sec = 300` under `[mcp_servers.june]` in
`~/.codex/config.toml`; integration calls can exceed the 60 s default.
T3 Code inherits the config of the agent it hosts. Remove the old `executor`
entry from `~/.claude.json` and `~/.codex/config.toml` after the first
successful `execute` call.

## Using the gateway from an agent session

Two tools: `skills` (how-to plus the live connector inventory for the signed-in
June user) and `execute({ code })`, TypeScript against the `tools` proxy:

```ts
// discover, then call by full address
const { items } = await tools.search({ query: "posthog query" });
await tools.describe.tool({ path: items[0].path });
await tools[items[0].path]({ ... });
// add a remote MCP server from the session
await tools.executor.mcp.addServer({ transport: "remote", name: "...", endpoint: "https://.../mcp" });
```

Connections are per June user and are managed in June (Settings → Integrations)
or by the connect link
`https://www.dearjune.ai/api/integrations/oauth/start?integration=<slug>&redirectTo=/dashboard/integrations`
that `execute` returns when a call hits a missing or expired connection. There
are no approvals on this surface; calls run as the signed-in user.

## Connections that matter per project

Registered in Nicolai's June account on 2026-10-02 (all OAuth, authorise once
via the connect link):

| Service | June slug | Scope / notes |
| --- | --- | --- |
| WorkOS | `mcp_workos_com` | One connection per WorkOS team: dearJune (June / nicoolai), fifthset (project `project_01M17PHKZ48KF4AFT7GZBHB2M1`, prod env `environment_01M17PHMGQN6FBX7MGR9NNH1TG`, owns the FifthSet JWT template), Nunc (Nunc / Mietprofi). Name connections after the team. |
| PostHog | `mcp_posthog_com` | One login, many orgs. `exec` tool: `switch-organization` then `switch-project` before project-scoped calls. dearJune = 217098, FifthSet = 261148, Nunc = 13059, Mietprofi = 253630. |
| Neon | `mcp_neon_tech` | accounts `apex` and `nicolai@schmid.uno`. |
| Attio | `mcp_attio_com` | workspaces `drio`, `nicolai-ai`. |
| Cal.com | `mcp_cal_com` | personal. |
| Apify | `mcp_apify_com` | personal. |
| Cloudflare | `mcp_cloudflare_com` | personal. |
| Cosma | `cosma_app` | cosmo. |
| Linkup | `mcp_linkupapi_com` | nicolai. |
| Jamie | `mcp_meetjamie_ai` | personal. |
| Stripe | `mcp_stripe_com` | mosaic. |
| Subzero | `www_subzero_to` | drio. |
| Mosaic | `mosaic_nicolaischmid_com` | already in June. |
| Attaché | (added by hand, see below) | Nicolai's document vault and signing. Not registered yet on 2026-12-09. |

Not yet in June: `vercel` (team `wasc`, API key) and `documenso_v2_api` were
OpenAPI integrations on Executor Cloud; they come back through the vendors'
MCP servers or `@executor-js/plugin-openapi` when first missed.

WorkOS MCP usage: `list_operations` (optionally `{operation}` for parameters),
`query {operation, environment_id, variables}` and `mutate {...}`. JWT
templates: `jwtTemplate` / `jwtTemplateContent` (read), `validateJwtTemplate`,
`previewJwtTemplate` (render for a real user id), `upsertJwtTemplate`,
`deleteJwtTemplate`. Environment ids come from `dashboardSession`; do not
confuse `environment_…` with `client_…` ids.

## Attaché (document vault, signing)

Added 2026-12-09 for agents that run a signing round (upload a PDF, request
signatures, get the signed copy) without the web app.

- **Endpoint:** `https://mcp.attache.run/` (Streamable HTTP, stateless; since
  2026-12-09, Attaché decision M31). `https://apis-http.attache.run/mcp` stays
  served for connections made before.
- **Auth:** OAuth 2.1 with Dynamic Client Registration and PKCE (`S256`), public
  client (`token_endpoint_auth_method: none`); authorization server
  `https://apis-http.attache.run/auth` (resource metadata at
  `https://mcp.attache.run/.well-known/oauth-protected-resource`); scopes
  `openid profile email offline_access`, resource `https://mcp.attache.run/`. Consent can
  narrow the client (permissions, sensitive documents); signing needs
  `original`, `pages` and `write`.
- **Register:** neither the gateway sandbox (`executor.mcp.addServer` answers
  "not available to integration code") nor a June thread can add a server.
  An organization admin adds it once on the organization's page in June (remote
  MCP server, the endpoint above); then Connect on June's Integrations page and
  approve the OAuth prompt. Registered 2026-12-09 as `mcp_attache_run`
  (`tools.mcp_attache_run.user.personal.*`).
- **Files through the gateway (Attaché decision M32):** the sandbox takes at
  most 20,000 characters of code and drops embedded files, and June redacts
  `token=` values in tool results, so a link Attaché makes reaches the agent
  without its token. The agent makes the key itself and sends only its hash;
  the key never passes the gateway:
  ```sh
  K=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')   # new key per link
  H=$(printf %s "$K" | shasum -a 256 | cut -d' ' -f1)                 # key_sha256
  # execute: prepare_upload({ workspace_id, files: [{ filename, size_bytes, sha256, key_sha256: H }] })
  curl -sS --fail-with-body --data-binary @file.pdf "<upload_url>?token=$K"
  # execute: prepare_download({ document_id, file_id, key_sha256: H })
  curl -sS --fail-with-body -o out.pdf "<download_url>?token=$K"
  ```
  Never send or expect base64 PDFs through `execute`; a `.typ` of a few kB fits
  `add_file` inline.
- **Typst documents (recommended pattern, `docs/mcp.md` "Typst documents"):**
  one Attaché document per contract, every step a file of it:
  1. the `.typ` as `source` (`prepare_upload`, or `role: "source"` with
     `document_id`);
  2. each render with `prepare_upload` + `document_id`, `role: "rendered"`,
     `derived_from: [<source file_id>]`, `derivation: { tool: "typst",
     version, parameters: "--input price=… --input price_at=<timestamp>" }`,
     `make_primary: true`;
  3. the signed copy arrives as `signed` from the signing round, with the
     audit log beside it.
- **Signing round:** `docs/mcp.md` "Signing round" in the Attaché repository
  (`request_signature` with signer keys as the PDF names them, `signing_order`,
  `preview_signature_fields`, `send_signature_request` returns an approval link
  for Nicolai, `get_signature_request`, then `prepare_download` of
  `signed_file_id` and `audit_file_id`).
