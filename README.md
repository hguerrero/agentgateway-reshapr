# reShapr + agentgateway (standalone): gateway-only exposure

This repo runs [Pattern 3 of the reShapr/agentgateway integration](https://github.com/reshaprio/community/tree/main/community-contributions/integrations/agentgateway#pattern-3-gateway-only-exposure) with **agentgateway standalone** (a single binary and a YAML file) instead of Kubernetes. Everything else runs in Docker Compose.

[reShapr](https://reshapr.io) turns an API (here Open-Meteo, from its OpenAPI spec) into an MCP server. agentgateway is the only front door: MCP clients **and** the user's browser only ever talk to `http://localhost:8080`.

```mermaid
flowchart LR
  C[MCP client] -->|/mcp-open-meteo<br/>JWT validated| AG[agentgateway :8080]
  B[User's browser] -->|/elicitation/*<br/>no JWT policy| AG
  B -->|login| KC[Keycloak :8180]
  AG -->|token forwarded| RP[reShapr proxy :7777]
  RP -->|validates token again| KC
  RP -->|backend token| API[api.open-meteo.com]
```

What you get:

- **Two token checks (zero trust).** agentgateway validates the user's token (Keycloak realm `3rdparty`), forwards it, and reShapr validates it again.
- **OAuth elicitation.** The first tool call returns `input_required` with a login URL. The user signs in on a second realm (`backend`), and reShapr calls the API with *that* token.
- **No second public entry point.** The elicitation pages (`/elicitation/*`, `/static/*`) are routed by agentgateway too, on a separate route with no JWT policy (a browser has no bearer token). reShapr announces agentgateway's address (`RESHAPR_GATEWAY_FQDNS=localhost:8080`), so the URL handed to the client and the OAuth `redirect_uri` both point at the gateway.

## Prerequisites

- Docker with Compose
- [`agentgateway`](https://agentgateway.dev/docs/standalone/latest/) binary (tested with v1.8.1)
- `curl`, `jq`, and Node.js (the script uses `npx` to run the reShapr CLI; or `npm i -g @reshapr/reshapr-cli`)

Tested with agentgateway v1.8.1, reShapr 1.3.0, Keycloak 26.4, MCP protocol 2026-07-28.

## Run it

```bash
make up          # Keycloak (realms auto-imported), PostgreSQL, reShapr control plane + proxy
make setup       # import Open-Meteo, secret + OAuth plan, exposition /mcp/reshapr/open-meteo
make gateway     # agentgateway on :8080 (leave it running), then in another terminal:
make test        # walk through the flow, logging in with your browser
```

`make test-auto` does the same with a curl-driven login, and restarts the reShapr proxy first so the elicitation is replayed (reShapr caches the backend token per user, so a second run would skip the login).

What `make test` checks:

| Step | Expected |
|---|---|
| No token | `401` + `WWW-Authenticate: Bearer resource_metadata=...` from agentgateway |
| `/.well-known/oauth-protected-resource/mcp-open-meteo` | answered by agentgateway, points to Keycloak `3rdparty` |
| `server/discover`, `tools/list` | pass both token checks; tool `get_v1_forecast` |
| `tools/call` | `input_required` with `http://localhost:8080/elicitation/connect?...` |
| Browser login as `backend-user` | callback is served by agentgateway; page says the elicitation is complete |
| `tools/call` retry (`inputResponses` + `requestState`) | forecast from Open-Meteo |
| Tampered token | `401` from agentgateway |
| reShapr called directly without a token | `401` (reShapr does not trust the gateway blindly) |
| `/elicitation/` without a token | not `401`: the gateway applies no JWT policy there |

Demo credentials: `mcp-user / mcp-user` (realm `3rdparty`, client `mcp-client`), `backend-user / backend-user` (realm `backend`), Keycloak admin `admin / admin` on http://localhost:8180, reShapr admin `admin / password` on http://localhost:5555.

## How it maps to the Kubernetes version

| Upstream (Kubernetes) | This repo (standalone) |
|---|---|
| `AgentgatewayBackend` + `HTTPRoute` | one `route` with an `mcp` backend and a `static`-style target (`host`, `port`, `path`) |
| `AgentgatewayPolicy` `jwtAuthentication` + `mcp.resourceMetadata` | route policy `mcpAuthentication` (`issuer`, `jwks.url`, `resourceMetadata`) |
| `preserveToken: true` | target policy `backendAuth: passthrough: {}` |
| `/elicitation/` `HTTPRoute` + `ReferenceGrant` | a second `route` with a plain HTTP backend; no cross-namespace grant needed |
| `helm upgrade ... gateway.fqdns=... ingress.enabled=false` | `RESHAPR_GATEWAY_FQDNS` in `docker-compose.yml`; the proxy has no Ingress to remove |
| Keycloak behind an HTTPS Ingress with a self-signed certificate | plain HTTP on `localhost:8180`, so nothing has to trust a custom CA |

Standalone also has an OpenAPI-to-MCP bridge (`openapi` targets), which Kubernetes mode lacks. This demo does not use it: generating the MCP server (and the OAuth elicitation) is reShapr's job.

### Two addresses for Keycloak

Keycloak is fixed to `KC_HOSTNAME=http://localhost:8180`, so every token's `iss` is that URL. Who calls it decides the address:

| Caller | Address | Why |
|---|---|---|
| Browser, agentgateway (runs on the host) | `http://localhost:8180` | public URL |
| reShapr proxy (a container): JWKS and token endpoint | `http://keycloak:8080` | `localhost` inside the container is the container |

The authorization endpoint in the reShapr secret is the public one (the browser opens it), the token endpoint is the in-network one (the proxy calls it). `scripts/setup-reshapr.sh` has both.

## Files

```
docker-compose.yml          Keycloak, PostgreSQL, reShapr control plane and proxy
keycloak/                   realms 3rdparty and backend (imported on start)
agentgateway/config.yaml    the two routes: MCP with JWT, elicitation without
scripts/setup-reshapr.sh    reShapr CLI: import, secret, OAuth plan, exposition
scripts/test-mcp.sh         the step-by-step check above
```

## Notes and limits

- **The proxy port is published.** agentgateway runs on the host, so `reshapr-proxy` is published on `127.0.0.1:7777` for it to reach. Nothing else should use it (step 9 shows it refuses unauthenticated calls anyway). If you run agentgateway as a container in the same Compose network, drop that `ports:` entry and use `reshapr-proxy` as the target host.
- **Why forward the token?** Without `backendAuth.passthrough`, agentgateway strips the validated token and reShapr answers `401`. We checked: the rejection then comes from reShapr, which proves the second validation.
- **Audience validation is off** on both sides (the demo tokens carry no audience). In real use, set `audiences` in `mcpAuthentication` and `--oauth2StaticAudiences` in the reShapr plan.
- **`config.session.key`** in `agentgateway/config.yaml` is a fixed demo value. Without it agentgateway generates one and writes it into the file on first start. Use your own (`openssl rand -hex 32`).
- **Run `make setup` once per fresh stack.** `make down` deletes the data; then `make up && make setup` again.
- The realms use the password grant and `sslRequired: none`. Both are for a local demo only.
- MCP Inspector (client `mcp-client`, redirect `http://localhost:6274/*` is registered) was not tested here; the curl script is the verified path.

## Cleanup

```bash
make down        # stop Compose and delete its volumes
# stop agentgateway with Ctrl-C
```
