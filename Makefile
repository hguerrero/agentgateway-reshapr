.PHONY: up setup gateway test test-auto down reset

up:        ## Start Keycloak, PostgreSQL, reShapr control plane + proxy
	docker compose up -d --wait

setup:     ## Import Open-Meteo, create the OAuth plan and expose it (run once per fresh stack)
	./scripts/setup-reshapr.sh

gateway:   ## Run agentgateway (standalone) in the foreground on :8080
	agentgateway -f agentgateway/config.yaml

test:      ## Walk through the flow; log in with your browser during the elicitation
	./scripts/test-mcp.sh

test-auto: ## Same, but a curl-driven login (replays the elicitation from scratch)
	RESET=1 AUTO=1 ./scripts/test-mcp.sh

down:      ## Stop the stack and delete its data
	docker compose down -v
