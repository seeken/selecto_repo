defmodule SelectoRepo.AssociationWritesTest do
  @moduledoc """
  Children that an association takes to their parent by more than their keys: a write
  compares them in its own statement, not with the cone as it was loaded.
  """
  use ExUnit.Case, async: true

  alias Selecto.Repo
  alias Selecto.Repo.Session

  @postgres SelectoDBPostgreSQL.Adapter
  @sqlite SelectoDBSQLite.Adapter

  @tables [
    "orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, day DATE)",
    """
    lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, sku TEXT, kind TEXT,
      from_day DATE)
    """,
    "parts (id INTEGER PRIMARY KEY, tenant_id INTEGER, line_id INTEGER, sku TEXT, kind TEXT)",
    "picks (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, line_id INTEGER)"
  ]

  # The collection, and what takes line 11 out of it.
  @leaves [
    {"good_lines", "UPDATE lines SET kind = 'bad' WHERE id = 11"},
    {"current_lines", "UPDATE lines SET from_day = '2027-01-01' WHERE id = 11"},
    {"picked_lines", "DELETE FROM picks WHERE line_id = 11"}
  ]

  @edits [
    %{"update" => [%{"id" => 11, "sku" => "new"}]},
    %{"delete" => [%{"id" => 11}]},
    %{"update" => [%{"id" => 10, "sku" => "new"}, %{"id" => 11, "sku" => "new"}]}
  ]

  setup context do
    if context[:postgres], do: postgres(), else: sqlite()
  end

  defp sqlite do
    {:ok, conn} = @sqlite.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Exqlite.Sqlite3.close(conn) end)
    prepare(@sqlite, conn, &exec!(@sqlite, conn, &1))
  end

  defp postgres do
    options = SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
    schema = "selecto_repo_members_#{System.unique_integer([:positive])}"
    {:ok, other} = Postgrex.start_link(Keyword.put(options, :pool_size, 1))

    for sql <- ["CREATE SCHEMA #{schema}", "SET search_path TO #{schema}"],
        do: Postgrex.query!(other, sql, [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(Keyword.put(options, :pool_size, 1))
      Postgrex.query!(conn, "DROP SCHEMA #{schema} CASCADE", [])
    end)

    {:ok, conn} = @postgres.connect(options ++ [parameters: [search_path: schema]])
    @postgres |> prepare(conn, &Postgrex.query!(other, &1, [])) |> Map.put(:other, other)
  end

  defp prepare(adapter, conn, exec) do
    for table <- @tables, do: exec.("CREATE TABLE #{table}")
    exec.("INSERT INTO orders VALUES (1, 7, '2026-01-05')")

    for id <- [10, 11],
        do: exec.("INSERT INTO lines VALUES (#{id}, 7, 1, 'x', 'good', '2026-01-01')")

    exec.("INSERT INTO parts VALUES (20, 7, 10, 'x', 'good')")
    exec.("INSERT INTO picks VALUES (1, 7, 1, 10), (2, 7, 1, 11)")

    %{
      adapter: adapter,
      conn: conn,
      exec: exec,
      session: Session.new!(adapter: adapter, connection: conn, tenant: 7)
    }
  end

  for {adapter, tags} <- [{"SQLite", []}, {"PostgreSQL", [postgres: true]}] do
    describe "#{adapter}:" do
      @describetag tags

      test "a child of the association is written", context do
        for {name, _leave} <- @leaves do
          assert {:ok, _} = update(context, find(context, name), name, hd(@edits))
          assert [[10, _], [11, "new"]] = skus(context)
          context.exec.("UPDATE lines SET sku = 'x'")
        end

        assert {:ok, _} =
                 update(
                   context,
                   find(context, "picked_lines"),
                   "picked_lines",
                   Enum.at(@edits, 1)
                 )

        assert skus(context) == [[10, "x"]]
      end

      test "a child that has left it since the load is refused", context do
        for {name, leave} <- @leaves, edit <- @edits do
          cone = find(context, name)
          context.exec.(leave)

          assert 409 == status(update(context, cone, name, edit))
          assert skus(context) == [[10, "x"], [11, "x"]]

          context.exec.("UPDATE lines SET kind = 'good', from_day = '2026-01-01'")
          context.exec.("DELETE FROM picks")
          context.exec.("INSERT INTO picks VALUES (1, 7, 1, 10), (2, 7, 1, 11)")
        end
      end

      test "a child that the write takes out of it, or a new one outside it, is refused",
           context do
        for {name, inside, outside} <- [
              {"good_lines", %{"kind" => "good"}, %{"kind" => "bad"}},
              {"current_lines", %{"from_day" => ~D[2026-01-05]}, %{"from_day" => ~D[2026-01-06]}}
            ] do
          fields = for field <- Map.keys(inside), do: "#{name}.#{field}"
          update = &%{"update" => [Map.put(&1, "id", 11)]}
          create = &%{"create" => [Map.merge(&1, %{"id" => 12, "sku" => "new"})]}

          for edit <- [update, create] do
            before = read(context, "SELECT * FROM lines ORDER BY id")

            assert 409 ==
                     status(update(context, find(context, name, fields), name, edit.(outside)))

            assert read(context, "SELECT * FROM lines ORDER BY id") == before
            assert {:ok, _} = update(context, find(context, name, fields), name, edit.(inside))
          end

          context.exec.("DELETE FROM lines WHERE id = 12")
          context.exec.("UPDATE lines SET kind = 'good', from_day = '2026-01-01'")
        end
      end

      test "so is a child of a child", context do
        edit = %{"update" => [%{"id" => 10, "sku" => "new", "good_parts" => hd_edit(20)}]}
        name = "good_lines"

        assert {:ok, _} = update(context, find(context, name), name, edit)
        assert read(context, "SELECT sku FROM parts") == [["new"]]
        for table <- ~w(lines parts), do: context.exec.("UPDATE #{table} SET sku = 'x'")

        cone = find(context, name)
        context.exec.("UPDATE parts SET kind = 'bad'")
        assert 409 == status(update(context, cone, name, edit))
        assert read(context, "SELECT sku FROM parts") == [["x"]]
      end

      test "one update may write a child and the row that joins it", context do
        for edit <- [hd(@edits), Enum.at(@edits, 1)] do
          cone = find(context, "picked_lines", ["picks.id"])
          edits = %{"picked_lines" => edit, "picks" => %{"delete" => [%{"id" => 2}]}}

          context.exec.("UPDATE picks SET order_id = 2 WHERE id = 2")

          assert 409 ==
                   status(Repo.update_cone(cone, edits, session: context.session))

          context.exec.("UPDATE picks SET order_id = 1 WHERE id = 2")
          assert {:ok, _} = Repo.update_cone(cone, edits, session: context.session)
          assert read(context, "SELECT id FROM picks") == [[1]]
          context.exec.("INSERT INTO picks VALUES (2, 7, 1, 11)")
        end
      end
    end
  end

  @tag :postgres
  test "PostgreSQL: a write that waits for the child sees what the other session did",
       context do
    for {name, leave} <- @leaves,
        edit <- @edits,
        lock <- ["UPDATE lines SET sku = 'held' WHERE id = 11", "LOCK TABLE lines IN SHARE MODE"],
        # The write has locked line 11 when it waits for the table.
        not (String.starts_with?(lock, "LOCK") and String.contains?(leave, "UPDATE lines")),
        leaves? <- [true, false] do
      cone = find(context, name)

      {:ok, write} =
        Postgrex.transaction(context.other, fn other ->
          Postgrex.query!(other, lock, [])
          write = Task.async(fn -> update(context, cone, name, edit) end)
          await_waiting(other)
          if leaves?, do: Postgrex.query!(other, leave, [])
          write
        end)

      result = Task.await(write)

      if leaves? do
        assert 409 == status(result)
        assert [[10, "x"], [11, sku]] = skus(context)
        assert sku in ["x", "held"]
      else
        assert {:ok, _} = result
      end

      for table <- ~w(lines picks), do: context.exec.("DELETE FROM #{table}")

      context.exec.(
        "INSERT INTO lines SELECT id, 7, 1, 'x', 'good', '2026-01-01' FROM generate_series(10, 11) id"
      )

      context.exec.("INSERT INTO picks VALUES (1, 7, 1, 10), (2, 7, 1, 11)")
    end
  end

  defp hd_edit(id), do: %{"update" => [%{"id" => id, "sku" => "new"}]}

  defp find(context, name, more \\ []) do
    nested =
      if name == "good_lines",
        do: ["good_lines.good_parts.id", "good_lines.good_parts.sku"],
        else: []

    fields = ["id", "#{name}.id", "#{name}.sku"] ++ nested ++ more

    assert {:ok, cone} =
             context.session |> Repo.from(orders()) |> Repo.select(fields) |> Repo.find_cone(1)

    cone
  end

  defp update(context, cone, name, edit),
    do: Repo.update_cone(cone, %{name => edit}, session: context.session)

  defp status({:error, %{code: code} = error}) do
    assert to_string(code) == "cardinality_mismatch"
    Repo.Error.http_status(error)
  end

  defp skus(context), do: read(context, "SELECT id, sku FROM lines ORDER BY id")

  defp read(context, sql), do: exec!(context.adapter, context.conn, sql).rows

  defp exec!(adapter, conn, sql) do
    assert {:ok, result} = adapter.execute(conn, sql, [], [])
    result
  end

  defp await_waiting(other, tries \\ 500) do
    waiting =
      "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted " <>
        "AND pg_backend_pid() = ANY (pg_blocking_pids(pid)))"

    case Postgrex.query!(other, waiting, []).rows do
      [[true]] ->
        :ok

      _not_yet when tries > 0 ->
        Process.sleep(10)
        await_waiting(other, tries - 1)
    end
  end

  defp orders do
    association = fn queryable, extra ->
      Map.merge(
        %{queryable: queryable, owner_key: :id, related_key: :order_id, cardinality: :many},
        extra
      )
    end

    associations = %{
      good_lines: association.(:lines, %{field: :good_lines, where: %{kind: "good"}}),
      current_lines:
        association.(:lines, %{
          field: :current_lines,
          conditions: [%{left: :day, op: :gte, right: :from_day}]
        }),
      picked_lines:
        association.(:lines, %{
          field: :picked_lines,
          related_key: :id,
          through: %{table: "picks", owner_key: :order_id, related_key: :line_id}
        }),
      picks: association.(:picks, %{field: :picks})
    }

    domain("orders", [id: :integer, tenant_id: :integer, day: :date], associations, %{
      good_lines: owned(lines(), :order_id),
      current_lines: owned(lines(), :order_id),
      picked_lines: owned(lines(), :order_id),
      picks: owned(domain("picks", pick_columns(), %{}, %{}), :order_id)
    })
  end

  defp lines do
    parts = %{
      good_parts: %{
        queryable: :parts,
        field: :good_parts,
        owner_key: :id,
        related_key: :line_id,
        cardinality: :many,
        where: %{kind: "good"}
      }
    }

    domain("lines", line_columns(), parts, %{
      good_parts: owned(domain("parts", part_columns(), %{}, %{}), :line_id)
    })
  end

  defp line_columns do
    [
      id: :integer,
      tenant_id: :integer,
      order_id: :integer,
      sku: :string,
      kind: :string,
      from_day: :date
    ]
  end

  defp part_columns,
    do: [id: :integer, tenant_id: :integer, line_id: :integer, sku: :string, kind: :string]

  defp pick_columns,
    do: [id: :integer, tenant_id: :integer, order_id: :integer, line_id: :integer]

  defp owned(domain, child_key) do
    %{
      writable: true,
      cardinality: :many,
      ownership: :composition,
      domain: domain,
      parent_key: :id,
      child_key: child_key,
      identity_fields: [:id],
      allowed_ops: [:insert, :update, :delete],
      write: %{modes: [:delta]}
    }
  end

  defp domain(table, columns, associations, relationships) do
    fields =
      for {field, _type} <- columns,
          field != :tenant_id,
          into: %{},
          do: {field, %{insertable: true, updatable: field != :id}}

    schemas = %{
      lines: relation("lines", line_columns(), %{}),
      parts: relation("parts", part_columns(), %{}),
      picks: relation("picks", pick_columns(), %{})
    }

    %{
      name: table,
      source: relation(table, columns, associations),
      schemas: schemas,
      joins:
        Map.new(associations, fn {name, _} -> {name, %{type: :left, name: to_string(name)}} end),
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: Map.put(fields, :tenant_id, %{insertable: true, immutable: true}),
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}},
        relationships: relationships
      }
    }
  end

  defp relation(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
      associations: associations
    }
  end
end
