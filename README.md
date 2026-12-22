# Selecto.Repo

Domain-governed repository, read-only shaped projections, and editable cones for [Selecto](https://github.com/seeken/selecto).

## Concepts

- **Read-only shaped projections (`rows/1`, `row/1`, `find_row/2`)** return plain nested maps (apex + to-one rims + to-many child lists) with zero cone overhead and full support for aggregates and expressions.
- **Editable cones (`as_cones/1`, `as_cone/1`, `find_cone/2`)** load governed graphs whose query selection defines the exact write boundary (`prepare_update_cone/3`, `preview/1`, `execute/1`, `update_cone/3`).
- **Anchor roots:** Child-only cone edits compile to `SelectoUpdato.anchor/2` (`SELECT ... FOR UPDATE` on PostgreSQL, `SELECT ...` on SQLite) — never issuing a fake `UPDATE` on the untouched parent row.
- **Fail-closed safety:** Omitting a baseline child from a flat list never implicitly deletes (`:repo_child_omitted`), to-one rims are strictly read-only (`:rim_read_only`), host-bound `bind_on_create` fields refuse client values, `append_only` relationships refuse updates/deletes, and missing/stale `row_revision` tokens fail with `:row_revision_required` (428) / `:stale_revision` (412).

## Development

```bash
mise run check          # compile --warnings-as-errors + format check
mise run test           # unit, StreamData property, and SQLite tests
mise run pg:ram:start   # start ephemeral RAM-disk PostgreSQL
mise run test:db        # run full suite including :postgres concurrency tests
mise run pg:ram:stop    # stop and detach RAM PostgreSQL
mise run pg:ram:status  # confirm STOPPED
```
