# Selecto.Repo

Domain-governed repository, read-only shaped projections, and editable cones for [Selecto](https://github.com/seeken/selecto).

## Concepts

- **Read-only shaped projections (`rows/1`, `row/1`, `find_row/2`)** return plain nested maps (apex + to-one rims + to-many child lists) with zero cone overhead and full support for aggregates and expressions.
- **Editable cones (`as_cones/1`, `as_cone/1`, `find_cone/2`)** load governed graphs whose query selection defines the exact write boundary (`prepare_update_cone/3`, `preview/1`, `execute/1`, `update_cone/3`).
- **Anchor roots:** Child-only cone edits compile to `SelectoUpdato.anchor/2` (`SELECT ... FOR UPDATE` on PostgreSQL, `SELECT ...` on SQLite) — never issuing a fake `UPDATE` on the untouched parent row.
- **Fail-closed safety:** Omitting a baseline child from a flat list never implicitly deletes (`:repo_child_omitted`), to-one rims are strictly read-only (`:rim_read_only`), host-bound `bind_on_create` fields refuse client values, `append_only` relationships refuse updates/deletes, and missing/stale `row_revision` tokens fail with `:row_revision_required` (428) / `:stale_revision` (412).

## What a query returns

- **Rows and cones** carry the root's primary key beside the selected fields. A **summary** carries only what was selected. A `rows/1` query is a summary if it has a `group_by/2`, selects an aggregate, or is `distinct/2`.
- **`distinct/2`** returns each combination of the selected root and rim fields once. It is refused with `:repo_invalid_argument` for selected expressions, for an order by a field that is not selected, for child collections without the primary key, and for grouped fields that are not selected. Cones refuse it, as they refuse `group_by/2`.
- **Child collections in a summary** need the parent field they are keyed by in `group_by/2`.
- **Output names** are unique. A second output of the same name is refused with `:repo_invalid_argument`, and `details.output` names it.
- **A path into a JSON column** (`"metadata.warehouse.zone"`) is an output with the path as its name, in a row or in a child of one. Cones refuse it, as they refuse every expression.
- **Limits:** `row/1` and `as_cone/1` fail with `:repo_multiple_matches` if the query matches more than one row. A `limit/2` of 1 takes the first.
- **Withheld fields:** `rows/1`, `where/2`, `order_by/2` and cones refuse a field that the domain withholds (`redact_fields`, or `hidden`, `internal` or `redacted` in its `columns`), also when the host's own code names it. This differs from the ORMs for Perl and other languages, where a read-only query and a native filter of the host may read such a field.
- **Associations** apply all their conditions (`where`, `conditions`, `through`, scope keys) to rims, filters and child collections. A new child, and a changed one as the update leaves it, has to meet the `where` and the `conditions` too; otherwise the write is refused in the same way. The statement that updates or deletes such a child contains them as well: if another session has taken the child out of the association since the cone was loaded, the write is refused with `:cardinality_mismatch` (409). If the same update also writes the table that a `through` names, as a collection of its own, the children are compared just before the write.

`Selecto.Repo.Registry` describes how `rim/3` and `owned/3` combine domains, and how a related domain's `required_filters` and redactions apply.

For an owned relationship, use the parent's primary key for writes.
If reads match children by a unique code, declare `conflict_targets: [[:code]]`
under `writes.operations.upsert`. A code reused across tenants does not
qualify. A composite target containing the tenant cannot make the code
unique on its own.

## What a write takes

A map or list given for a scalar field, or a map as an element of an array of scalars, is refused with `:invalid_value` (422) before the first write, for the root and for every child, by `preview/1` too. Fields of type `:json`, `:jsonb` and `:map` take maps and lists, and an expression built with `SelectoUpdato.Mutation` is a value of any scalar field.

A write whose `COMMIT` got no answer fails with `:transaction_outcome_unknown` (500): the connection was lost and the write may have been saved, so load the cone again before another attempt. `Selecto.Repo.Error.http_payload/1` gives this code to the client; it hides every other server error.

`:max_items` on a relationship also counts rows that others added after the cone was loaded.

## Development

```bash
mise run check          # compile --warnings-as-errors + format check
mise run test           # unit, StreamData property, and SQLite tests
mise run pg:ram:start   # start ephemeral RAM-disk PostgreSQL
mise run test:db        # run full suite including :postgres concurrency tests
mise run pg:ram:stop    # stop and detach RAM PostgreSQL
mise run pg:ram:status  # confirm STOPPED
```

`mise run test:db` names its server itself. To run `mix test --include postgres` on another one, set `SELECTO_POSTGRES_TEST_URL`, or `SELECTO_POSTGRES_TEST_HOST` and `SELECTO_POSTGRES_TEST_PORT`. There is no default: without a server the tests refuse to start.
