# 1. Standard library first

Status: accepted

## Context
The project is small and long-lived. Every dependency is code to audit, update and understand.

## Decision
Use the Go standard library for everything it covers well: `net/http` with `ServeMux` patterns,
`log/slog`, `encoding/json`, `embed`, `flag`, `crypto/rand`, `image/jpeg` and `image/png`,
`context`, `testing` and `httptest`. IDs come from PostgreSQL (`gen_random_uuid()`), not from a
UUID library.

Accepted exceptions: `uptrace/bun` (ORM and migrator, with `pgdialect` and `pgdriver`),
`coder/websocket` (no WebSocket in the standard library), `stretchr/testify` (assertions),
`golang.org/x/time/rate` (rate limits) and `golang.org/x/text/unicode/norm` (NFC of player
names).

## Consequences
Less dependency churn and a smaller attack surface, at the cost of writing a little plumbing
ourselves (middleware, a tiny migrations CLI). A new dependency requires a justification.
