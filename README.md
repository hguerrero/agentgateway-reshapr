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
- `curl` and `jq`
- Node.js, to install the reShapr CLI

Tested with agentgateway v1.8.1, reShapr 1.3.0, Keycloak 26.4, MCP protocol 2026-07-28.

Demo credentials: `mcp-user / mcp-user` (realm `3rdparty`, client `mcp-client`), `backend-user / backend-user` (realm `backend`), Keycloak admin `admin / admin` on http://localhost:8180, reShapr admin `admin / password` on http://localhost:5555.

## The demo, step by step

Run the commands from the root of this repo. Steps 9 onward share shell variables, so keep them in one terminal.

### Part 1: start the stack and configure reShapr

#### 1. Start Keycloak, PostgreSQL and reShapr

```bash
docker compose up -d --wait
```

Keycloak imports the two realms in `keycloak/` on start:

- `3rdparty` protects the MCP endpoint. MCP clients get their token here.
- `backend` protects the backend API. reShapr asks the end user to log in here (OAuth elicitation). Its `reshapr-proxy` client accepts `http://localhost:8080/elicitation/callback*` as a redirect URI: the gateway's address, not the proxy's.

#### 2. Install the reShapr CLI and log in to the control plane

```bash
npm install -g @reshapr/reshapr-cli
reshapr login --server http://localhost:5555 --username admin --password password
```

#### 3. Import the Open-Meteo OpenAPI spec

```bash
reshapr import -u https://raw.githubusercontent.com/open-meteo/open-meteo/refs/heads/main/openapi/forecast.yml
```

No `--backendEndpoint` here: the configuration plan in step 5 sets it.

#### 4. Create the elicitation secret

It tells reShapr how to start an OAuth flow on the `backend` realm.

```bash
reshapr secret create-elicitation backend-oauth \
  --oauth2ClientID 'reshapr-proxy' \
  --oauth2ClientSecret '4JKqglcdCa0tzLCJc1rzNhdOwqw5N2De' \
  --oauth2AuthorizationEndpoint 'http://localhost:8180/realms/backend/protocol/openid-connect/auth' \
  --oauth2TokenEndpoint 'http://keycloak:8080/realms/backend/protocol/openid-connect/token'
```

The two endpoints differ on purpose. The authorization endpoint is opened by the user's **browser**, so it is Keycloak's public URL. The token endpoint is called by the reShapr **proxy**, which is a container: `localhost` would be the container itself, so it uses the Compose service name. The client secret is the demo value defined in `keycloak/backend-realm.json`.

#### 5. Create the OAuth configuration plan

It validates `3rdparty` tokens on the MCP endpoint and hands the secret to the backend call.

```bash
SERVICE_ID="$(reshapr service list -o json | jq -er 'first(.[]) | .id')"
SECRET_ID="$(reshapr secret list -o json | jq -er 'first(.[]) | .id')"

reshapr config create-oauth 'oauth-with-elicitation' \
  --serviceId "$SERVICE_ID" \
  --backendEndpoint 'https://api.open-meteo.com' \
  --oauth2AuthorizationServers '["http://localhost:8180/realms/3rdparty"]' \
  --oauth2jwksUri 'http://keycloak:8080/realms/3rdparty/protocol/openid-connect/certs' \
  --oauth2Scopes '["openid"]' \
  --oauth2DisableAudienceValidation \
  --backendSecret "$SECRET_ID"
```

The authorization server is the token's `iss` claim (Keycloak is pinned to `http://localhost:8180`, so that is always the issuer). The JWKS URI is fetched by the proxy, so it uses the Compose service name. Audience validation is off because the demo tokens carry no audience.

#### 6. Expose it on the reShapr proxy

```bash
CONFIG_ID="$(reshapr config list -o json | jq -er 'first(.[] | select(.name == "oauth-with-elicitation") | .id)')"
reshapr expo create --configuration "$CONFIG_ID" --gateway-group 1 --name open-meteo
```

`--name` gives a stable path, `/mcp/<organization>/<name>`, so the MCP server is at `/mcp/reshapr/open-meteo` on the proxy. Without it reShapr only serves a generated `/mcp/<id>` path.

### Part 2: start agentgateway

#### 7. Run agentgateway

In a second terminal:

```bash
agentgateway -f agentgateway/config.yaml
```

`agentgateway/config.yaml` defines two routes on port 8080:

| Route | Matches | Policies | Backend |
|---|---|---|---|
| `reshapr-mcp` | `/mcp-open-meteo` and `/.well-known/oauth-protected-resource/mcp-open-meteo` | `mcpAuthentication` (Keycloak `3rdparty`, JWKS URL, resource metadata), CORS | MCP target `localhost:7777/mcp/reshapr/open-meteo`, with `backendAuth: passthrough` so the validated token reaches reShapr |
| `reshapr-elicitation` | `/elicitation/` and `/static/` | none | plain HTTP backend `localhost:7777` |

The second route is the point of Pattern 3. It is separate from the MCP route so the JWT policy does not apply to it: the browser has no bearer token on those pages. reShapr protects its callback with a signed `state`.

Check that it is up:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8080/.well-known/oauth-protected-resource/mcp-open-meteo
```

Expected: `200`.

### Part 3: play it as an MCP client

Back in the first terminal.

#### 8. Set the shell variables

```bash
export MCP=http://localhost:8080/mcp-open-meteo
export KC=http://localhost:8180
export PV=2026-07-28
# MCP 2026-07-28 puts protocol version, client info and capabilities in params._meta of every request.
# "elicitation.url" tells reShapr this client can open a login URL for the user.
export META='{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"demo","version":"0.1.0"},"io.modelcontextprotocol/clientCapabilities":{"elicitation":{"url":{}}}}'
```

Responses come back as server-sent events. Every command below extracts the JSON payload with `sed -n 's/^data: //p'`.

#### 9. Call without a token: agentgateway answers 401

```bash
curl -s -i -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: server/discover' \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:1,method:"server/discover",params:{_meta:$m}}')" | head -4
```

Expected: `HTTP/1.1 401 Unauthorized` and a `www-authenticate: Bearer resource_metadata="http://localhost:8080/.well-known/oauth-protected-resource/mcp-open-meteo"` header.

#### 10. Read the protected resource metadata

agentgateway answers this itself; the request never reaches reShapr.

```bash
curl -s http://localhost:8080/.well-known/oauth-protected-resource/mcp-open-meteo | jq .
```

Expected: `authorization_servers` is `["http://localhost:8180/realms/3rdparty"]`. This is how an MCP client discovers where to get a token.

#### 11. Get a token from Keycloak

A real client would run the authorization-code flow. For the demo we use the password grant, which is enabled on `mcp-client` for testing only.

```bash
TOKEN=$(curl -s "$KC/realms/3rdparty/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=mcp-client \
  -d username=mcp-user -d password=mcp-user -d scope=openid | jq -r .access_token)
echo "${#TOKEN} characters"
```

#### 12. Discover the server and list its tools

Both token checks pass: agentgateway validates the token and forwards it, and reShapr validates it again.

```bash
curl -s -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: server/discover' \
  -H "Authorization: Bearer $TOKEN" \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:2,method:"server/discover",params:{_meta:$m}}')" \
  | sed -n 's/^data: //p' | jq '.result._meta["io.modelcontextprotocol/serverInfo"]'
```

```bash
curl -s -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: tools/list' \
  -H "Authorization: Bearer $TOKEN" \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:3,method:"tools/list",params:{_meta:$m}}')" \
  | sed -n 's/^data: //p' | jq -r '.result.tools[].name'
```

Expected: the server is `Open-Meteo Weather Forecast API MCP server` and the tool is `get_v1_forecast`.

#### 13. Call the tool: reShapr asks for a backend login

The MCP token is valid, but reShapr has no token yet for the backend API.

```bash
R=$(curl -s -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: tools/call' -H 'Mcp-Name: get_v1_forecast' \
  -H "Authorization: Bearer $TOKEN" \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:4,method:"tools/call",params:{name:"get_v1_forecast",arguments:{latitude:"48.85",longitude:"2.35"},_meta:$m}}')" \
  | sed -n 's/^data: //p')
echo "$R" | jq .
```

Expected: `resultType` is `input_required`, with one `inputRequests` entry of mode `url`. Its URL points at **agentgateway**, not at the reShapr proxy:

```bash
echo "$R" | jq -r '.result.inputRequests[] | select(.params.mode=="url") | .params.url'
```

```
http://localhost:8080/elicitation/connect?elicitationId=...
```

That is `RESHAPR_GATEWAY_FQDNS` at work.

If you get `"resultType":"complete"` instead, reShapr already has a backend token for this user from an earlier run. See "Replay the elicitation" below.

#### 14. Log in as the backend user, in your browser

Open the URL from step 13. The browser follows this path, and every hop to `localhost:8080` is agentgateway:

1. `GET localhost:8080/elicitation/connect?...` (agentgateway, no JWT) returns a redirect to Keycloak's `backend` realm.
2. You log in as `backend-user` / `backend-user` on `localhost:8180`.
3. Keycloak redirects to `localhost:8080/elicitation/callback?code=...` (agentgateway again). reShapr exchanges the code for a backend token, over the in-network token endpoint.
4. The page says the elicitation is complete. A 404 for `/favicon.ico` in the console is harmless.

#### 15. Retry the call

Same request, plus the `inputResponses` (accept each elicitation) and the `requestState` that reShapr returned.

```bash
P=$(echo "$R" | jq -c '{name:"get_v1_forecast",arguments:{latitude:"48.85",longitude:"2.35"},
  inputResponses:(.result.inputRequests | with_entries(.value = {action:"accept"})),
  requestState:.result.requestState}')

curl -s -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: tools/call' -H 'Mcp-Name: get_v1_forecast' \
  -H "Authorization: Bearer $TOKEN" \
  -d "$(jq -cn --argjson m "$META" --argjson p "$P" '{jsonrpc:"2.0",id:5,method:"tools/call",params:($p + {_meta:$m})}')" \
  | sed -n 's/^data: //p' | jq '.result.resultType, (.result.content[0].text | fromjson | {latitude, longitude})'
```

Expected: `"complete"` and the coordinates, from a live Open-Meteo call made with the backend token.

### Part 4: check that the gateway is doing its job

#### 16. A tampered token is rejected by agentgateway

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: server/discover' \
  -H "Authorization: Bearer ${TOKEN%?}x" \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:6,method:"server/discover",params:{_meta:$m}}')"
```

Expected: `401`.

#### 17. reShapr does not trust the gateway blindly

Calling the proxy directly without a token is refused too.

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:7777/mcp/reshapr/open-meteo \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -H "MCP-Protocol-Version: $PV" -H 'Mcp-Method: server/discover' \
  -d "$(jq -cn --argjson m "$META" '{jsonrpc:"2.0",id:7,method:"server/discover",params:{_meta:$m}}')"
```

Expected: `401`.

#### 18. The elicitation pages need no token on the gateway

```bash
curl -s -o /dev/null -w '%{http_code}\n' 'http://localhost:8080/elicitation/connect?elicitationId=unknown'
```

Expected: any status except `401` (reShapr answers `400` for an unknown id). The gateway applies no JWT policy to `/elicitation/`.

#### 19. Optional: prove the second validation

In `agentgateway/config.yaml`, comment out the target's `policies:` block (the `backendAuth: passthrough: {}` lines) and restart agentgateway. Repeat step 12's `server/discover` call. It now returns `401`, and the `www-authenticate` header and the proxy log (`docker compose logs reshapr-proxy`, "Missing or invalid Authorization header") show that **reShapr** rejected it. agentgateway validated the token but, without passthrough, stripped it. Restore the block and restart agentgateway when you are done.

### Replay the elicitation

reShapr keeps the backend token it obtained, per user, so repeating steps 13 to 15 skips the login. To see the elicitation again, restart the proxy (it forgets cached tokens), then get a fresh token (step 11) and repeat steps 13 to 15:

```bash
docker compose restart reshapr-proxy
```

### Clean up

Stop agentgateway with Ctrl-C, then:

```bash
docker compose down -v
```

`-v` deletes the database. After that, start again from step 1: the reShapr configuration (steps 3 to 6) has to be recreated.

## How it maps to the Kubernetes version

| Upstream (Kubernetes) | This repo (standalone) |
|---|---|
| `AgentgatewayBackend` + `HTTPRoute` | one `route` with an `mcp` backend whose target is a `host`, `port` and `path` |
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

## Files

```
docker-compose.yml          Keycloak, PostgreSQL, reShapr control plane and proxy
keycloak/                   realms 3rdparty and backend (imported on start)
agentgateway/config.yaml    the two routes: MCP with JWT, elicitation without
```

## Notes and limits

- **The proxy port is published.** agentgateway runs on the host, so `reshapr-proxy` is published on `127.0.0.1:7777` for it to reach. Nothing else should use it (step 17 shows it refuses unauthenticated calls anyway). If you run agentgateway as a container in the same Compose network, drop that `ports:` entry and use `reshapr-proxy` as the target host.
- **Audience validation is off** on both sides (the demo tokens carry no audience). In real use, set `audiences` in `mcpAuthentication` and `--oauth2StaticAudiences` in the reShapr plan.
- **`config.session.key`** in `agentgateway/config.yaml` is a fixed demo value. Without it agentgateway generates one and writes it into the file on first start. Use your own (`openssl rand -hex 32`).
- The realms use the password grant and `sslRequired: none`. Both are for a local demo only.
- MCP Inspector (client `mcp-client`, redirect `http://localhost:6274/*` is registered) was not tested here; the curl steps above are the verified path.

## License

[Apache License 2.0](LICENSE). See [CONTRIBUTING.md](CONTRIBUTING.md) for how to contribute (commits must be signed off).
