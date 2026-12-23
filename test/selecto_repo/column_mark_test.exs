Code.require_file("test/support/column_mark_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoRepo.ColumnMarkTest do
  # A `hidden`, `internal` or `redacted` mark in the domain's own `columns` withholds that
  # path from the rows and the cones of a repository, as the same name in `redact_fields`.
  use ExUnit.Case, async: true

  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Session}
  alias SelectoDBSQLite.Adapter
  alias SelectoTest.ColumnMarkCases, as: Cases

  setup_all do
    {:ok, db} = Adapter.connect(database: ":memory:")
    for sql <- Cases.tables(), do: {:ok, _} = Adapter.execute(db, sql, [], [])
    %{db: db}
  end

  test "rows and cones", %{db: db} do
    from = fn document -> db |> session() |> Repo.from(domain(document)) end
    rows = &answer(fn -> Repo.rows(&1) end)
    cones = &answer(fn -> Repo.as_cones(&1) end)

    surfaces = %{
      "repo.order" => fn document, field ->
        document |> from.() |> Repo.select(["id"]) |> Repo.order_by(field) |> rows.()
      end,
      "repo.cone" => fn document, field ->
        document |> from.() |> Repo.select(["id", field]) |> cones.()
      end,
      "repo.default" => fn document, field ->
        {:ok, [cone | _]} = document |> from.() |> Repo.as_cones()
        if is_map_key(Cone.as_map(cone), field), do: :open, else: :not_listed
      end,
      "repo.update" => fn document, field ->
        writes = %{operations: %{update: %{enabled: true}}, fields: %{note: %{updatable: true}}}
        domain = document |> domain() |> Map.put(:writes, writes)
        {:ok, cone} = db |> session() |> Repo.from(domain) |> Repo.as_cone(1)
        answer(fn -> Repo.update_cone(cone, %{field => "new"}, session: session(db)) end)
      end
    }

    failures = Cases.failures(surfaces)
    assert failures == [], Enum.join(failures, "\n")
  end

  # Selecto refuses a withheld field in every query, so a read-only one is no exception.
  test "read-only rows and conditions refuse what redact_fields refuses", %{db: db} do
    uses = [
      {"repo.rows", &Repo.select(&1, ["id", &2])},
      {"repo.where", &(&1 |> Repo.select(["id"]) |> Repo.where({&2, :not_null}))}
    ]

    for {surface, use} <- uses, {document, field, _expected} <- Cases.cases(surface) do
      marked =
        for {name, %{} = column} <- document["columns"] || %{},
            true in Map.values(column),
            do: name

      withheld = marked ++ (document["redact_fields"] || [])
      read = fn document -> db |> session() |> Repo.from(domain(document)) |> use.(field) end
      answer = answer(fn -> document |> read.() |> Repo.rows() end)

      if field in withheld do
        listed = document |> Map.delete("columns") |> Map.put("redact_fields", withheld)
        assert {:refused, _} = answer
        assert answer == answer(fn -> listed |> read.() |> Repo.rows() end)
      else
        assert {document["columns"], field, answer} == {document["columns"], field, :open}
      end
    end
  end

  test "a child collection whose key is withheld is refused", %{db: db} do
    for key <- ["items.id", "items.order_id"] do
      document = Map.put(Cases.document("none"), "columns", %{key => %{"hidden" => true}})
      query = db |> session() |> Repo.from(domain(document)) |> Repo.select(["id", "items.sku"])
      assert {:error, %{code: :repo_invalid_argument}} = Repo.rows(query)
    end
  end

  defp session(db), do: Session.new!(adapter: Adapter, connection: db, unscoped: true)

  defp domain(document) do
    {:ok, domain} = Selecto.Domain.load_json(Jason.encode!(document))
    domain
  end

  defp answer(read) do
    case read.() do
      {:ok, _} -> :open
      {:error, error} -> {:refused, {error.type, error.message}}
    end
  rescue
    error in ArgumentError -> {:refused, error.message}
  end
end
