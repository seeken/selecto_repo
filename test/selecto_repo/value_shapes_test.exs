defmodule SelectoRepo.ValueShapesTest do
  @moduledoc """
  A map or list is no value of a scalar field, in a cone's root and in its
  children, on SQLite and on PostgreSQL.
  """
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Session}
  alias SelectoUpdato.Mutation

  @sqlite SelectoDBSQLite.Adapter
  @postgres SelectoDBPostgreSQL.Adapter

  @scalars [
    name: {:string, "text"},
    n: {:integer, "integer"},
    price: {:decimal, "numeric(12,2)"},
    ratio: {:float, "double precision"},
    open: {:boolean, "boolean"},
    day: {:date, "date"},
    opens: {:time, "time"},
    local: {:naive_datetime, "timestamp"},
    at: {:utc_datetime, "timestamptz"},
    ref: {:uuid, "uuid"},
    raw: {:binary, "bytea"}
  ]
  @columns @scalars ++ [doc: {:jsonb, "jsonb"}, tags: {{:array, :string}, "text[]"}]
  @structures [%{"sql" => "evil"}, %{sql: "evil"}, %{}, ["evil"], [], [%{"sql" => "evil"}]]

  setup context do
    {adapter, conn, temporary} =
      if context[:postgres] do
        options = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
        {:ok, conn} = @postgres.connect(options)
        {@postgres, conn, "TEMPORARY"}
      else
        {:ok, conn} = @sqlite.connect(database: ":memory:", temp_store: :memory)
        on_exit(fn -> Exqlite.Sqlite3.close(conn) end)
        {@sqlite, conn, ""}
      end

    columns = Enum.map_join(@columns, ", ", fn {name, {_type, sql}} -> "#{name} #{sql}" end)

    for sql <- [
          "CREATE #{temporary} TABLE shape_items (id INTEGER PRIMARY KEY, tenant_id INTEGER, #{columns})",
          "CREATE #{temporary} TABLE shape_parts (id INTEGER PRIMARY KEY, tenant_id INTEGER, item_id INTEGER, #{columns})",
          "INSERT INTO shape_items (id, tenant_id, name, n) VALUES (1, 7, 'one', 1)",
          "INSERT INTO shape_parts (id, tenant_id, item_id, name) VALUES (10, 7, 1, 'ten'), (11, 7, 1, 'eleven')"
        ],
        do: assert({:ok, _} = adapter.execute(conn, sql, [], []))

    session = Session.new!(adapter: adapter, connection: conn, tenant: 7)
    %{adapter: adapter, conn: conn, session: session, cone: cone!(session)}
  end

  defp build(name, keys) do
    columns = keys ++ Enum.map(@columns, fn {name, {type, _sql}} -> {name, type} end)

    %{
      name: name,
      source: %{
        source_table: name,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true}
        },
        fields:
          Map.new(columns, fn {field, _} -> {field, %{insertable: true, updatable: true}} end),
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}}
      }
    }
  end

  defp items do
    parts = build("shape_parts", id: :integer, tenant_id: :integer, item_id: :integer)

    "shape_items"
    |> build(id: :integer, tenant_id: :integer)
    |> put_in([:writes, :relationships], %{
      parts: %{
        writable: true,
        cardinality: :many,
        ownership: :composition,
        domain: parts,
        parent_key: :id,
        child_key: :item_id,
        identity_fields: [:id],
        allowed_ops: [:insert, :update, :delete],
        write: %{modes: [:delta]}
      }
    })
    |> put_in([:source, :associations], %{
      parts: %{
        queryable: :parts,
        field: :parts,
        owner_key: :id,
        related_key: :item_id,
        cardinality: :many
      }
    })
    |> Map.merge(%{
      schemas: %{parts: parts.source},
      joins: %{parts: %{type: :left, name: "parts"}}
    })
  end

  defp cone!(session) do
    fields = Enum.map(@columns, fn {name, _} -> to_string(name) end)

    assert {:ok, %Cone{} = cone} =
             session
             |> Repo.from(items())
             |> Repo.select(["id" | fields] ++ Enum.map(["id" | fields], &"parts.#{&1}"))
             |> Repo.as_cone(1)

    cone
  end

  defp rows(%{adapter: adapter, conn: conn}) do
    for table <- ["shape_items", "shape_parts"] do
      {:ok, result} = adapter.execute(conn, "SELECT * FROM #{table} ORDER BY id", [], [])
      result.rows
    end
  end

  for {adapter, tags} <- [{"SQLite", []}, {"PostgreSQL", [postgres: true]}] do
    describe "#{adapter}:" do
      @describetag tags

      test "a map or list in a scalar field is refused before a write", context do
        %{session: session, cone: cone} = context
        before = rows(context)

        cases =
          for({field, _} <- @scalars, value <- @structures, do: {to_string(field), value}) ++
            [{"tags", %{"sql" => "evil"}}, {"tags", ["a", %{"sql" => "evil"}]}]

        for {field, value} <- cases do
          bad = %{field => value}
          update = &Repo.update_cone(cone, &1, session: session)
          fine = %{"id" => 11, "name" => "changed"}

          for {name, result} <- [
                {"update", update.(bad)},
                {"new child",
                 update.(%{
                   "name" => "changed",
                   "parts" => %{"create" => [Map.put(bad, "id", 12)], "update" => [fine]}
                 })},
                {"changed child",
                 update.(%{
                   "name" => "changed",
                   "parts" => %{"update" => [fine, Map.put(bad, "id", 10)]}
                 })},
                {"new row", Repo.create_cone(session, items(), Map.put(bad, "id", 2))},
                {"child of a new row",
                 Repo.create_cone(session, items(), %{
                   "id" => 2,
                   "name" => "two",
                   "parts" => %{"create" => [%{"id" => 12}, Map.put(bad, "id", 13)]}
                 })}
              ] do
            assert {:error, %Error{} = error} = result
            assert error.code == :invalid_value, "#{field} #{name}: #{inspect(error)}"
            assert Repo.Error.http_status(error) == 422
          end

          # The preview compiles the same statements and sends none.
          with {:ok, plan} <-
                 Repo.prepare_update_cone(cone, %{"parts" => %{"create" => [bad]}},
                   session: session
                 ),
               do: assert({:error, %Error{code: :invalid_value}} = Repo.preview(plan))
        end

        assert rows(context) == before
      end

      test "an expression stays a value", %{session: session, cone: cone} do
        assert {:ok, cone} =
                 Repo.update_cone(cone, %{"n" => Mutation.increment(:n)}, session: session)

        assert cone.value["n"] == 2
      end
    end
  end

  @tag :postgres
  test "PostgreSQL: a JSON field takes maps and lists, and an array its list", context do
    %{session: session, cone: cone} = context

    assert {:ok, cone} =
             Repo.update_cone(
               cone,
               %{
                 "doc" => %{"sql" => "kept"},
                 "tags" => ["a", "b"],
                 "parts" => %{
                   "create" => [%{"id" => 12, "doc" => [%{"sql" => "kept"}]}],
                   "update" => [%{"id" => 10, "doc" => %{"a" => [1]}}]
                 }
               },
               session: session
             )

    assert cone.value["doc"] == %{"sql" => "kept"}
    assert cone.value["tags"] == ["a", "b"]

    assert %{10 => %{"a" => [1]}, 12 => [%{"sql" => "kept"}]} =
             cone |> Cone.children(:parts) |> Map.new(&{&1["id"], &1["doc"]})
  end
end
