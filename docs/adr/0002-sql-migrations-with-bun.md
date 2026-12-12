# 2. SQL migrations run by bun's migrator, queries with bun models

Status: accepted

## Context
The schema relies on features that do not map well to ORM struct tags: partial unique indexes,
`CHECK` constraints, composite foreign keys and `NULLS NOT DISTINCT`. Queries, on the other hand,
are many and change often.

## Decision
The schema is written as plain, transactional SQL files (`.tx.up.sql` / `.tx.down.sql`), embedded
in the binary and run by `bun/migrate` through a small `cmd/migrate` built on `flag`. Enumerations
are `text` plus `CHECK`, not PostgreSQL enums.

Queries are the other way around: every table has a bun model, and every query (repositories,
seed, integration-test fixtures) uses the bun query builder with those models. SQL text exists only
in the migrations and in the test helper that resets the schema.

## Consequences
The schema is explicit and reviewable as SQL, and each column is named in one place for queries.
A model must list every column of its table, and migration SQL cannot contain the question mark
character (bun treats it as a placeholder).
