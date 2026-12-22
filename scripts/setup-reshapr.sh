#!/usr/bin/env bash
# Configure reShapr for the demo:
#   1. import the Open-Meteo OpenAPI spec (reShapr turns it into an MCP server);
#   2. create an Elicitation secret, so reShapr can start an OAuth flow on the `backend` realm;
#   3. create a Configuration Plan that validates `3rdparty` tokens on the MCP endpoint and
#      uses that secret for the backend API;
#   4. expose it on the reShapr proxy (gateway group 1).
set -euo pipefail

CTRL=${CTRL:-http://localhost:5555}
PLAN=${PLAN:-oauth-with-elicitation}
# The CLI runs on the host. Install it with `npm i -g @reshapr/reshapr-cli`, or let npx fetch it.
if command -v reshapr >/dev/null 2>&1; then
  reshapr() { command reshapr "$@"; }
else
  reshapr() { npx -y @reshapr/reshapr-cli@1.3.0 "$@"; }
fi

echo "==> Logging in to the control plane ($CTRL)"
reshapr login --server "$CTRL" --username admin --password password

echo "==> Importing the Open-Meteo OpenAPI spec (no backend endpoint yet: the plan sets it)"
reshapr import -u https://raw.githubusercontent.com/open-meteo/open-meteo/refs/heads/main/openapi/forecast.yml

SERVICE_ID="$(reshapr service list -o json | jq -er 'first(.[]) | .id')"

echo "==> Creating the Elicitation secret (OAuth flow on the backend realm)"
# The authorization endpoint is opened by the user's BROWSER: public Keycloak URL.
# The token endpoint is called by the reShapr PROXY (a container): in-network Keycloak URL.
reshapr secret create-elicitation backend-oauth \
  --oauth2ClientID 'reshapr-proxy' \
  --oauth2ClientSecret '4JKqglcdCa0tzLCJc1rzNhdOwqw5N2De' \
  --oauth2AuthorizationEndpoint 'http://localhost:8180/realms/backend/protocol/openid-connect/auth' \
  --oauth2TokenEndpoint 'http://keycloak:8080/realms/backend/protocol/openid-connect/token'
SECRET_ID="$(reshapr secret list -o json | jq -er 'first(.[]) | .id')"

echo "==> Creating the '$PLAN' configuration plan"
# Authorization server = the `iss` claim (public URL). JWKS = in-network URL (the proxy is a container).
reshapr config create-oauth "$PLAN" \
  --serviceId "$SERVICE_ID" \
  --backendEndpoint 'https://api.open-meteo.com' \
  --oauth2AuthorizationServers '["http://localhost:8180/realms/3rdparty"]' \
  --oauth2jwksUri 'http://keycloak:8080/realms/3rdparty/protocol/openid-connect/certs' \
  --oauth2Scopes '["openid"]' \
  --oauth2DisableAudienceValidation \
  --backendSecret "$SECRET_ID"
CONFIG_ID="$(reshapr config list -o json | jq -er --arg n "$PLAN" 'first(.[] | select(.name == $n) | .id)')"

echo "==> Exposing it on the reShapr proxy"
# --name gives a stable path: /mcp/<organization>/<name>
reshapr expo create --configuration "$CONFIG_ID" --gateway-group 1 --name open-meteo

echo
echo "==> Exposition: agentgateway/config.yaml targets /mcp/reshapr/open-meteo"
reshapr expo list
