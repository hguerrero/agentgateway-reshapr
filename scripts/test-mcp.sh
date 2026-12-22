#!/usr/bin/env bash
# End-to-end check of Pattern 3 (MCP protocol 2026-07-28), step by step.
#
#   ./scripts/test-mcp.sh          # you log in with your browser during the elicitation step
#   AUTO=1 ./scripts/test-mcp.sh   # the script plays the browser with curl (backend-user)
#   RESET=1 ./scripts/test-mcp.sh  # first restart the reShapr proxy to forget cached backend tokens
#
# reShapr keeps the backend token it obtained through elicitation, so the second run for the same
# user skips the login (steps 6-7 are then reported as skipped). Use RESET=1 to replay the flow.
#
# Requires: curl, jq. agentgateway on :8080 and the compose stack up, reShapr configured.
set -uo pipefail

AG=${AG:-http://localhost:8080}
MCP=$AG/mcp-open-meteo
KC=${KC:-http://localhost:8180}
RESHAPR_DIRECT=${RESHAPR_DIRECT:-http://localhost:7777/mcp/reshapr/open-meteo}
PV=2026-07-28
META=$(jq -cn --arg pv "$PV" '{"io.modelcontextprotocol/protocolVersion":$pv,
  "io.modelcontextprotocol/clientInfo":{name:"agw-reshapr-demo",version:"0.1.0"},
  "io.modelcontextprotocol/clientCapabilities":{elicitation:{url:{}}}}')   # URL-mode elicitation
FAIL=0
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=1; }
check(){ if [ "$1" = "$2" ]; then ok "$3 ($1)"; else bad "$3: expected $2, got $1"; fi; }

# mcp <url> <id> <method> <params-json> <token> [extra curl args]  -> prints the JSON-RPC message
mcp() {
  local url=$1 id=$2 m=$3 p=$4 tok=$5; shift 5
  local h=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream'
           -H "MCP-Protocol-Version: $PV" -H "Mcp-Method: $m")
  [ "$m" = tools/call ] && h+=(-H "Mcp-Name: $(jq -r .name <<<"$p")")
  [ -n "$tok" ] && h+=(-H "Authorization: Bearer $tok")
  local body; body=$(jq -cn --argjson id "$id" --arg m "$m" --argjson p "$p" --argjson meta "$META" \
    '{jsonrpc:"2.0",id:$id,method:$m,params:($p + {_meta:$meta})}')
  curl -s "${h[@]}" "$@" -d "$body" "$url"
}
payload() { sed -n 's/^data: //p; /^{/p' | tail -1; }
status()  { mcp "$1" 99 server/discover '{}' "$2" -o /dev/null -w '%{http_code}'; }

if [ "${RESET:-0}" = 1 ]; then
  echo "== 0. Restarting the reShapr proxy (forgets cached backend tokens)"
  (cd "$(dirname "$0")/.." && docker compose restart reshapr-proxy >/dev/null && \
    until [ "$(docker compose ps reshapr-proxy --format '{{.Health}}')" = healthy ]; do sleep 2; done)
fi

echo "== 1. No token: agentgateway answers 401 + WWW-Authenticate"
hdr=$(mcp "$MCP" 1 server/discover '{}' '' -o /dev/null -D -)
check "$(head -1 <<<"$hdr" | awk '{print $2}')" 401 "status"
grep -qi 'www-authenticate:.*resource_metadata=' <<<"$hdr" && ok "resource_metadata advertised" || bad "no resource_metadata"

echo "== 2. Protected resource metadata (served by agentgateway, never reaches reShapr)"
meta=$(curl -s "$AG/.well-known/oauth-protected-resource/mcp-open-meteo")
check "$(jq -r '.authorization_servers[0]' <<<"$meta")" "$KC/realms/3rdparty" "authorization server"

echo "== 3. Token from Keycloak (realm 3rdparty, password grant: for testing only)"
TOKEN=$(curl -s "$KC/realms/3rdparty/protocol/openid-connect/token" -d grant_type=password \
  -d client_id=mcp-client -d username=mcp-user -d password=mcp-user -d scope=openid | jq -r '.access_token // empty')
[ -n "$TOKEN" ] && ok "got a token" || { bad "no token (is Keycloak up?)"; exit 1; }

echo "== 4. server/discover and tools/list through agentgateway (both validations pass)"
d=$(mcp "$MCP" 2 server/discover '{}' "$TOKEN" | payload)
check "$(jq -r '.result._meta["io.modelcontextprotocol/serverInfo"].name' <<<"$d")" \
  "Open-Meteo Weather Forecast API MCP server" "serverInfo"
t=$(mcp "$MCP" 3 tools/list '{}' "$TOKEN" | payload)
check "$(jq -r '.result.tools[0].name' <<<"$t")" get_v1_forecast "first tool"

ARGS='{"latitude":"48.85","longitude":"2.35","current":"temperature_2m"}'
CALL=$(jq -cn --argjson a "$ARGS" '{name:"get_v1_forecast",arguments:$a}')

echo "== 5. tools/call: reShapr needs a backend token -> input_required + elicitation URL"
R=$(mcp "$MCP" 4 tools/call "$CALL" "$TOKEN" | payload)
if [ "$(jq -r '.result.resultType' <<<"$R")" = complete ]; then
  ok "complete: backend token already cached from an earlier login (RESET=1 replays the elicitation)"
  echo "== 6-7. Skipped"
  jq -r '.result.content[0].text' <<<"$R" | jq -c '{latitude,longitude}'
else
  check "$(jq -r '.result.resultType' <<<"$R")" input_required "resultType"
  URL=$(jq -r '[.result.inputRequests[] | select(.params.mode=="url") | .params.url][0] // empty' <<<"$R")
  case $URL in
    "$AG"/elicitation/*) ok "elicitation URL points to agentgateway: $URL" ;;
    *) bad "elicitation URL does not point to agentgateway: '$URL'"; exit 1 ;;
  esac

  echo "== 6. The user logs in on the backend realm (through agentgateway)"
  if [ "${AUTO:-0}" = 1 ]; then
    jar=$(mktemp); trap 'rm -f "$jar"' EXIT
    # connect -> 303 to Keycloak -> login form -> POST credentials -> 302 to /elicitation/callback on agentgateway
    login=$(curl -s -L -c "$jar" -b "$jar" "$URL")
    action=$(grep -o 'action="[^"]*"' <<<"$login" | head -1 | sed 's/action="//;s/"$//;s/&amp;/\&/g')
    done_page=$(curl -s -L -c "$jar" -b "$jar" "$action" --data-urlencode username=backend-user \
      --data-urlencode password=backend-user --data-urlencode credentialId=)
    grep -q 'is now complete' <<<"$done_page" && ok "elicitation complete (callback served by agentgateway)" \
      || bad "elicitation did not complete"
  else
    echo "  Open this URL in your browser, log in as backend-user / backend-user:"
    echo "    $URL"
    read -r -p "  Press Enter once the page says the elicitation is complete... " _ </dev/tty
  fi

  echo "== 7. Retry with inputResponses + requestState: reShapr calls Open-Meteo with the backend token"
  P=$(jq -c --argjson c "$CALL" '$c + {inputResponses:(.result.inputRequests | with_entries(.value = {action:"accept"})),
       requestState:.result.requestState}' <<<"$R")
  F=$(mcp "$MCP" 5 tools/call "$P" "$TOKEN" | payload)
  check "$(jq -r '.result.resultType' <<<"$F")" complete "resultType"
  jq -r '.result.content[0].text // .error' <<<"$F" | jq -c '{latitude,longitude}' 2>/dev/null
fi

echo "== 8. Tampered token: rejected by agentgateway"
check "$(status "$MCP" "${TOKEN%?}x")" 401 "status"

echo "== 9. Zero trust: reShapr called directly without a token is refused too"
check "$(status "$RESHAPR_DIRECT" '')" 401 "status"

echo "== 10. The elicitation pages need no JWT on agentgateway (a browser has no bearer token)"
code=$(curl -s -o /dev/null -w '%{http_code}' "$AG/elicitation/connect?elicitationId=unknown")
[ "$code" != 401 ] && ok "no 401 from the gateway on /elicitation/ ($code, answered by reShapr)" || bad "gateway demands a JWT on /elicitation/"

echo; [ $FAIL = 0 ] && echo "All checks passed." || { echo "Some checks failed."; exit 1; }
