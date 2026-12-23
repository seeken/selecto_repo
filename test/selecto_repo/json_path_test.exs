defmodule SelectoRepo.JsonPathTest do
  @moduledoc "A path into a JSON column is an output of a row, on SQLite and on PostgreSQL."
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.Session

  @sqlite SelectoDBSQLite.Adapter
  @postgres SelectoDBPostgreSQL.Adapter
  @path "metadata.warehouse.zone"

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

    for sql <- [
          "CREATE #{temporary} TABLE boxes (id INTEGER PRIMARY KEY, metadata JSONB, parts INTEGER, box_id INTEGER)",
          ~s|INSERT INTO boxes VALUES (1, '{"warehouse":{"zone":"a"}}', 1, NULL)|,
          ~s|INSERT INTO boxes VALUES (2, '{"warehouse":{"zone":"b"}}', 1, 1), (3, NULL, 1, 1)|
        ],
        do: assert({:ok, _} = adapter.execute(conn, sql, [], []))

    %{session: Session.new!(adapter: adapter, connection: conn, unscoped: true)}
  end

  for {adapter, tags} <- [{"SQLite", []}, {"PostgreSQL", [postgres: true]}] do
    describe "#{adapter}:" do
      @describetag tags

      test "a path is selected, filtered, sorted and grouped by", %{session: session} do
        query = session |> Repo.from(domain()) |> Repo.select([@path]) |> Repo.order_by("id")

        assert {:ok, [%{"id" => 1, @path => "a"}, %{"id" => 2, @path => "b"}, %{@path => nil}]} =
                 Repo.rows(query)

        assert {:ok, [%{"id" => 2}]} = query |> Repo.where({@path, "b"}) |> Repo.rows()

        assert {:ok, [%{@path => "a", "count_id" => 1} | _]} =
                 session
                 |> Repo.from(domain())
                 |> Repo.select([@path, {:count, "id"}])
                 |> Repo.group_by(@path)
                 |> Repo.order_by(@path)
                 |> Repo.rows()
      end

      test "a child collection has paths of its own", %{session: session} do
        assert {:ok, %{"inner" => [%{"id" => 2, @path => "b"}, %{"id" => 3, @path => nil}]}} =
                 session
                 |> Repo.from(domain())
                 |> Repo.select(["id", "inner.#{@path}"])
                 |> Repo.find_row(1)
      end

      test "a relationship's name is the relationship's", %{session: session} do
        query = session |> Repo.from(domain(:metadata)) |> Repo.select(["id", "metadata.id"])

        assert {:ok, %{"metadata" => [%{"id" => 2}, %{"id" => 3}]}} = Repo.find_row(query, 1)

        assert {:error, %Error{code: :repo_unknown_field}} =
                 session
                 |> Repo.from(domain(:metadata))
                 |> Repo.select(["metadata.zone"])
                 |> Repo.rows()
      end

      test "a cone refuses a path, and so does a column of another type", %{session: session} do
        assert {:error, %Error{code: :repo_query_not_updatable}} =
                 session |> Repo.from(domain()) |> Repo.select(["id", @path]) |> Repo.as_cones()

        assert {:error, %Error{code: :repo_unknown_relationship}} =
                 session |> Repo.from(domain()) |> Repo.select(["parts.zone"]) |> Repo.rows()
      end
    end
  end

  defp domain(inner \\ :inner) do
    association = %{
      queryable: :boxes,
      field: inner,
      owner_key: :id,
      related_key: :box_id,
      cardinality: :many
    }

    source = %{
      source_table: "boxes",
      primary_key: :id,
      fields: [:id, :metadata, :parts, :box_id],
      redact_fields: [],
      columns: %{
        id: %{type: :integer},
        metadata: %{type: :jsonb},
        parts: %{type: :integer},
        box_id: %{type: :integer}
      },
      associations: %{}
    }

    %{
      name: "boxes",
      source: %{source | associations: %{inner => association}},
      schemas: %{boxes: source},
      joins: %{inner => %{type: :left, name: "inner"}}
    }
  end
end
