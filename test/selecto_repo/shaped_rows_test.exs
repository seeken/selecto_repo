defmodule SelectoRepo.ShapedRowsTest do
  @moduledoc """
  What `rows/1` and the cone loaders return: associations with conditions, grouping,
  `distinct/2`, output names and limits, on SQLite and on PostgreSQL.
  """
  use ExUnit.Case, async: true

  import Selecto.Expr, only: [as: 2, count: 1, sum: 1]

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Registry, Session}

  @sqlite SelectoDBSQLite.Adapter
  @postgres SelectoDBPostgreSQL.Adapter

  defmodule Domains do
    @moduledoc false
    @orders [
      id: :integer,
      tenant_id: :integer,
      code: :string,
      status: :string,
      day: :date,
      customer_id: :integer
    ]
    @lines [
      id: :integer,
      tenant_id: :integer,
      order_id: :integer,
      sku: :string,
      kind: :string,
      from_day: :date
    ]
    @customers [
      id: :integer,
      tenant_id: :integer,
      name: :string,
      active: :boolean,
      secret: :string
    ]

    def relation(table, columns, associations \\ %{}) do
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

    defp writable(source) do
      fields =
        Map.new(source.fields -- [:id], fn
          :tenant_id -> {:tenant_id, %{insertable: true, immutable: true}}
          field -> {field, %{insertable: true, updatable: true}}
        end)

      %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: fields,
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        }
      }
    end

    def domain(name, source, extra \\ %{}) do
      Map.merge(
        %{name: name, source: source, schemas: %{}, joins: %{}, writes: writable(source)},
        extra
      )
    end

    def orders, do: domain("orders", relation("orders", @orders))
    def lines, do: domain("lines", relation("lines", @lines))
    def customers, do: domain("customers", relation("customers", @customers))

    # Orders whose related tables are declared by hand, without any registry.
    def authored do
      source =
        relation("orders", @orders, %{
          customer: %{
            queryable: :customers,
            field: :customer,
            owner_key: :customer_id,
            related_key: :id,
            cardinality: :one,
            where: %{active: true}
          },
          lines: lines_association(%{field: :lines}),
          good_lines: lines_association(%{field: :good_lines, where: %{kind: "good"}}),
          current_lines:
            lines_association(%{
              field: :current_lines,
              conditions: [%{left: :day, op: :gte, right: :from_day}]
            }),
          tags: %{
            queryable: :tags,
            field: :tags,
            owner_key: :id,
            related_key: :id,
            cardinality: :many,
            through: %{table: "order_tags", owner_key: :order_id, related_key: :tag_id}
          }
        })

      lines =
        relation("lines", @lines, %{
          order: %{
            queryable: :orders,
            field: :order,
            owner_key: :order_id,
            related_key: :id,
            cardinality: :one
          }
        })

      domain("orders", source, %{
        schemas: %{
          customers: relation("customers", @customers),
          orders: relation("orders", @orders),
          lines: lines,
          tags: relation("tags", id: :integer, tenant_id: :integer, label: :string),
          order_tags:
            relation("order_tags",
              id: :integer,
              tenant_id: :integer,
              order_id: :integer,
              tag_id: :integer
            )
        },
        joins: %{
          customer: %{type: :left, name: "customer"},
          lines: %{
            type: :left,
            name: "lines",
            joins: %{order: %{type: :left, name: "order"}}
          },
          good_lines: %{type: :left, name: "good lines"},
          current_lines: %{type: :left, name: "current lines"},
          tags: %{type: :left, name: "tags"}
        }
      })
    end

    # The conditional collection as an owned, writable one.
    def authored_owned do
      put_in(authored(), [:writes, :relationships], %{
        good_lines: %{
          writable: true,
          cardinality: :many,
          ownership: :composition,
          domain: lines(),
          parent_key: :id,
          child_key: :order_id,
          identity_fields: [:id],
          allowed_ops: [:insert, :update, :delete],
          write: %{modes: [:delta]}
        }
      })
    end

    defp lines_association(extra) do
      Map.merge(
        %{queryable: :lines, owner_key: :id, related_key: :order_id, cardinality: :many},
        extra
      )
    end
  end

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
          "TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT, active BOOLEAN, secret TEXT)",
          """
          TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, code TEXT, status TEXT,
            day DATE, customer_id INTEGER)
          """,
          """
          TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER, sku TEXT,
            kind TEXT, from_day DATE)
          """,
          "TABLE tags (id INTEGER PRIMARY KEY, tenant_id INTEGER, label TEXT)",
          """
          TABLE order_tags (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER,
            tag_id INTEGER)
          """
        ],
        do: exec!(adapter, conn, "CREATE #{temporary} #{sql}")

    for sql <- [
          """
          INSERT INTO customers VALUES (1, 7, 'Ann', true, 's'), (2, 7, 'Bob', false, 's'),
            (3, 9, 'Eve', true, 's'), (4, 7, NULL, true, 's')
          """,
          """
          INSERT INTO orders VALUES (1, 7, 'A', 'open', '2026-01-05', 1),
            (2, 7, 'A', 'open', '2026-01-05', 1), (3, 7, 'B', 'shut', '2026-01-05', 2),
            (4, 7, 'C', 'open', '2026-01-05', NULL), (5, 9, 'Z', 'other', '2026-01-05', 3)
          """,
          """
          INSERT INTO lines VALUES (10, 7, 1, 'x', 'good', '2026-01-01'),
            (11, 7, 1, 'y', 'bad', '2026-02-01'), (12, 7, 3, 'z', 'good', '2026-01-01'),
            (13, 9, 1, 'other tenant', 'good', '2026-01-01')
          """,
          "INSERT INTO tags VALUES (1, 7, 'red'), (2, 7, 'blue')",
          # The last row is another tenant's, for an order and a tag of this one.
          """
          INSERT INTO order_tags VALUES (1, 7, 1, 1), (2, 7, 1, 2), (3, 7, 1, 2), (4, 7, 2, 1),
            (5, 9, 2, 2)
          """
        ],
        do: exec!(adapter, conn, sql)

    %{
      adapter: adapter,
      conn: conn,
      session: Session.new!(adapter: adapter, connection: conn, tenant: 7)
    }
  end

  defp exec!(adapter, conn, sql) do
    assert {:ok, result} = adapter.execute(conn, sql, [], [])
    result
  end

  defp from(session, fields, domain \\ Domains.authored()),
    do: session |> Repo.from(domain) |> Repo.select(fields)

  defp rows!(query) do
    assert {:ok, rows} = Repo.rows(query)
    rows
  end

  defp refused!(result) do
    assert {:error, %Error{code: :repo_invalid_argument} = error} = result
    error
  end

  for {adapter, tags} <- [{"SQLite", []}, {"PostgreSQL", [postgres: true]}] do
    describe "#{adapter}: associations with conditions" do
      @describetag tags

      test "keep their where, conditions and through on child collections", %{session: session} do
        for {fields, name, key, expected} <- [
              {~w(id lines.sku), "lines", "sku", [["x", "y"], [], ["z"], []]},
              {~w(id good_lines.sku), "good_lines", "sku", [["x"], [], ["z"], []]},
              {~w(id current_lines.sku), "current_lines", "sku", [["x"], [], ["z"], []]},
              {~w(id tags.label), "tags", "label", [["red", "blue"], ["red"], [], []]}
            ] do
          query = session |> from(fields) |> Repo.order_by("id")
          shape = fn row -> Enum.map(row[name], & &1[key]) end

          assert query |> rows!() |> Enum.map(shape) == expected, name
          assert {:ok, cones} = Repo.as_cones(query)
          assert Enum.map(cones, &shape.(&1.value)) == expected, name
          assert {:ok, cone} = Repo.find_cone(query, 1)
          assert shape.(cone.value) == hd(expected), name
        end
      end

      test "keep their where on rims", %{session: session} do
        query = session |> from(~w(id customer.name)) |> Repo.order_by("id")

        assert Enum.map(rows!(query), & &1["customer"]) ==
                 [%{"name" => "Ann"}, %{"name" => "Ann"}, nil, nil]
      end

      test "a child collection reads its own rims", %{session: session} do
        assert {:ok, row} = session |> from(~w(id lines.order.code)) |> Repo.find_row(1)
        assert Enum.map(row["lines"], & &1["order"]["code"]) == ["A", "A"]
      end

      test "limit what a cone can write", %{session: session} do
        assert {:ok, cone} =
                 session
                 |> from(~w(id good_lines.id good_lines.sku), Domains.authored_owned())
                 |> Repo.find_cone(1)

        assert Enum.map(Cone.children(cone, :good_lines), & &1["id"]) == [10]

        update = fn id ->
          Repo.update_cone(
            cone,
            %{"good_lines" => %{"update" => [%{"id" => id, "sku" => "new"}]}},
            session: session
          )
        end

        assert {:error, %Error{code: :repo_unknown_child_identity}} = update.(11)
        assert {:ok, updated} = update.(10)
        assert Enum.map(Cone.children(updated, :good_lines), & &1["sku"]) == ["new"]
      end
    end

    describe "#{adapter}: order" do
      @describetag tags

      test "sorts in every direction and spelling", %{session: session} do
        ids = fn query -> Enum.map(rows!(query), & &1["id"]) end
        query = from(session, ["id"])

        for dir <- [:desc, "desc", "DESC", "Desc", :desc_nulls_last, "desc_nulls_first"] do
          assert query |> Repo.order_by("id", dir) |> ids.() == [4, 3, 2, 1], inspect(dir)
          assert query |> Repo.order_by({"id", dir}) |> ids.() == [4, 3, 2, 1], inspect(dir)
        end

        for spec <- [[desc: :id], {:desc, "id"}, Selecto.Expr.desc("id"), [{:id, :desc}]] do
          assert query |> Repo.order_by(spec) |> ids.() == [4, 3, 2, 1], inspect(spec)
        end

        for spec <- [:id, "id", [asc: :id], {"id", "Asc"}, Selecto.Expr.asc_nulls_last("id")] do
          assert query |> Repo.order_by(spec) |> ids.() == [1, 2, 3, 4], inspect(spec)
        end
      end

      test "places nulls and sorts by an expression", %{session: session} do
        names = fn spec ->
          session
          |> from(["id", "customer.name"])
          |> Repo.order_by([spec, "id"])
          |> rows!()
          |> Enum.map(&(&1["customer"] && &1["customer"]["name"]))
        end

        assert names.(Selecto.Expr.desc_nulls_last("customer.name")) == ["Ann", "Ann", nil, nil]
        assert names.(Selecto.Expr.asc_nulls_first("customer.name")) == [nil, nil, "Ann", "Ann"]

        lower = {:func, "lower", ["code"]}

        assert session |> from(["code"]) |> Repo.order_by(lower, :desc) |> rows!() ==
                 session |> from(["code"]) |> Repo.order_by("code", :desc) |> rows!()
      end

      test "refuses an unknown direction", %{session: session} do
        query = from(session, ["id"])

        for order <- [
              &Repo.order_by(&1, "id", "descending"),
              &Repo.order_by(&1, "id", nil),
              &Repo.order_by(&1, {"id", :down}),
              &Repo.order_by(&1, [{"id", "desc; --"}])
            ] do
          assert_raise ArgumentError, ~r/unknown sort direction/, fn -> order.(query) end
        end
      end
    end

    describe "#{adapter}: conditions" do
      @describetag tags

      test "take a lone filter as they take a list of them", %{session: session} do
        for {filter, expected} <- [
              {{:or, [status: "shut", code: "C"]}, [3, 4]},
              {{:or, [{"status", "shut"}, {"code", "C"}]}, [3, 4]},
              {{:and, [status: "open", code: "A"]}, [1, 2]},
              {{:not, {:status, "open"}}, [3]},
              {{:not, {:or, [status: "shut", code: "C"]}}, [1, 2]},
              {Selecto.Expr.related_exists("lines"), [1, 3]},
              {Selecto.Expr.related_exists("lines", {"kind", "bad"}), [1]},
              {{:status, "shut"}, [3]},
              {{"customer_id", nil}, [4]}
            ],
            wrap <- [& &1, &[&1]] do
          query = session |> from(["id"]) |> Repo.where(wrap.(filter)) |> Repo.order_by("id")
          assert {filter, Enum.map(rows!(query), & &1["id"])} == {filter, expected}
          assert {:ok, cones} = Repo.as_cones(query)
          assert {filter, Enum.map(cones, & &1.id)} == {filter, expected}
        end

        query = session |> from(["id"]) |> Repo.where(%{or: [status: "shut", code: "C"]})
        assert length(rows!(query)) == 2
      end

      test "of a cone name no to-many relationship, however they do", %{session: session} do
        for filter <- [
              {:or, [{"lines.kind", "good"}, {"status", "open"}]},
              {:not, {"lines.kind", "good"}},
              {{:upper, "lines.kind"}, "GOOD"},
              Selecto.Expr.array_contains("lines.kind", ["good"])
            ] do
          assert {:error, %Error{code: :repo_query_not_updatable}} =
                   session |> from(["id"]) |> Repo.where(filter) |> Repo.as_cones()
        end
      end
    end

    describe "#{adapter}: grouping" do
      @describetag tags

      test "returns only what was selected", %{session: session} do
        by_status = fn fields ->
          session |> from(fields) |> Repo.group_by("status") |> Repo.order_by("status") |> rows!()
        end

        assert by_status.(["status"]) == [%{"status" => "open"}, %{"status" => "shut"}]

        assert by_status.(["status", {:count, "id"}]) ==
                 [%{"status" => "open", "count_id" => 3}, %{"status" => "shut", "count_id" => 1}]

        assert by_status.([as(count("id"), "n")]) == [%{"n" => 3}, %{"n" => 1}]
      end

      test "by a rim field does not split the groups by rim", %{session: session} do
        rows =
          session
          |> from(["customer.name", as(count("id"), "n")])
          |> Repo.group_by("customer.name")
          |> rows!()

        assert Enum.sort(rows) ==
                 [%{"customer" => nil, "n" => 2}, %{"customer" => %{"name" => "Ann"}, "n" => 2}]
      end

      test "aggregates alone give one row", %{session: session} do
        assert session |> from([as(count("id"), "n"), as(sum("id"), "s")]) |> rows!() ==
                 [%{"n" => 4, "s" => 10}]
      end

      test "loads child collections by a grouped key and refuses them otherwise", %{
        session: session
      } do
        fields = ["code", "lines.sku", as(count("status"), "n")]
        query = from(session, fields)

        assert [first | _] =
                 query |> Repo.group_by(["id", "code"]) |> Repo.order_by("id") |> rows!()

        assert %{"code" => "A", "n" => 1, "lines" => [%{"sku" => "x"}, %{"sku" => "y"}]} = first
        assert Map.keys(first) == ["code", "lines", "n"]

        error = query |> Repo.group_by("code") |> Repo.rows() |> refused!()
        assert error.details.field == "id"
      end

      test "an expression keeps the primary key and the child collections", %{session: session} do
        assert [row | _] =
                 session
                 |> from(["lines.sku", as({:upper, "status"}, "up")])
                 |> Repo.order_by("id")
                 |> rows!()

        assert %{"id" => 1, "up" => "OPEN", "lines" => [%{"sku" => "x"}, %{"sku" => "y"}]} = row
      end
    end

    describe "#{adapter}: distinct" do
      @describetag tags

      test "returns each combination of plain fields once", %{session: session} do
        distinct = fn fields -> session |> from(fields) |> Repo.distinct() end

        assert distinct.(["status"]) |> Repo.order_by("status", :desc) |> rows!() ==
                 [%{"status" => "shut"}, %{"status" => "open"}]

        assert distinct.(["status"]) |> Repo.order_by("status") |> Repo.limit(1) |> rows!() ==
                 [%{"status" => "open"}]

        assert distinct.(["code", "customer.name"]) |> rows!() |> Enum.sort() ==
                 [
                   %{"code" => "A", "customer" => %{"name" => "Ann"}},
                   %{"code" => "B", "customer" => nil},
                   %{"code" => "C", "customer" => nil}
                 ]

        assert {:error, %Error{code: :repo_multiple_matches}} = Repo.row(distinct.(["status"]))
      end

      test "removes the rows a to-many filter repeats", %{session: session} do
        query =
          session
          |> from(~w(id code lines.sku))
          |> Repo.where({"lines.kind", {:in, ["good", "bad"]}})
          |> Repo.order_by("id")

        assert Enum.map(rows!(query), & &1["id"]) == [1, 1, 3]

        assert [%{"id" => 1, "lines" => [_, _]}, %{"id" => 3, "lines" => [_]}] =
                 query |> Repo.distinct() |> rows!()
      end

      test "over grouped rows needs the grouped fields", %{session: session} do
        grouped = fn fields ->
          session |> from(fields) |> Repo.group_by("status") |> Repo.distinct() |> Repo.rows()
        end

        assert {:ok, [_, _]} = grouped.(["status", {:count, "id"}])
        assert refused!(grouped.([{:count, "id"}])).details.fields == ["status"]
      end

      test "is refused where it is not defined", %{session: session} do
        distinct = &(session |> from(&1) |> Repo.distinct())

        for query <- [
              distinct.([as({:upper, "status"}, "up")]),
              distinct.(["code", "lines.sku"]),
              distinct.(["status"]) |> Repo.order_by("code")
            ] do
          refused!(Repo.rows(query))
        end

        assert {:error, %Error{code: :repo_query_not_updatable}} =
                 Repo.as_cones(distinct.(["status"]))
      end
    end

    describe "#{adapter}: limits" do
      @describetag tags

      test "row and as_cone keep a smaller limit", %{session: session} do
        query = session |> from(["code"]) |> Repo.order_by("id")

        assert {:ok, %{"id" => 1}} = query |> Repo.limit(1) |> Repo.row()
        assert {:ok, %{"id" => 1}} = query |> Repo.limit(1) |> Repo.row_or_fail()
        assert {:ok, %Cone{id: 1}} = query |> Repo.limit(1) |> Repo.as_cone()
        assert {:ok, nil} = query |> Repo.limit(0) |> Repo.row()

        for limited <- [query, Repo.limit(query, 5)] do
          assert {:error, %Error{code: :repo_multiple_matches}} = Repo.row(limited)
          assert {:error, %Error{code: :repo_multiple_matches}} = Repo.as_cone(limited)
        end
      end
    end
  end

  describe "output names" do
    test "two outputs of one name are refused", %{session: session} do
      up = as({:upper, "status"}, "x")

      for {fields, name} <- [
            {[up, as({:lower, "status"}, "x")], "x"},
            {["status", as({:upper, "status"}, "status")], "status"},
            {[as({:upper, "status"}, "id")], "id"},
            {["lines.sku", as({:upper, "status"}, "lines")], "lines"},
            {["customer.name", as({:upper, "status"}, "customer")], "customer"},
            {[{:count, "id"}, as(sum("id"), "count_id")], "count_id"}
          ] do
        error = session |> from(fields) |> Repo.rows() |> refused!()
        assert error.details == %{code: error.code, output: name, reason: :duplicate_output}
        assert error.message =~ "'#{name}'"
      end
    end

    test "a field and a relationship of one name are refused in cones too", %{session: session} do
      domain =
        Domains.authored()
        |> update_in([:source, :fields], &[:customer | &1])
        |> put_in([:source, :columns, :customer], %{type: :string})

      query = from(session, ["customer", "customer.name"], domain)

      for result <- [Repo.rows(query), Repo.as_cones(query), Repo.find_cone(query, 1)] do
        assert refused!(result).details.output == "customer"
      end
    end

    test "repeating a selection is no conflict", %{session: session} do
      up = as({:upper, "status"}, "x")
      assert {:ok, row} = session |> from(["code", up, "code", up]) |> Repo.find_row(1)
      assert row == %{"id" => 1, "code" => "A", "x" => "OPEN"}
    end

    test "a function's own name is used", %{session: session} do
      fields = [{:func, "upper", ["status"], as: "up"}]
      assert {:ok, %{"up" => "OPEN"}} = session |> from(fields) |> Repo.find_row(1)
    end
  end

  describe "domains expanded by a registry" do
    defmodule ShopRegistry do
      @moduledoc false
      use Selecto.Repo.Registry

      domain(:orders, &__MODULE__.orders/0)
      domain(:plain_orders, &Domains.orders/0)
      domain(:odd_orders, &Domains.orders/0)
      domain(:lines, &__MODULE__.lines/0)
      domain(:odd_lines, &__MODULE__.odd_lines/0)
      domain(:customers, &__MODULE__.customers/0)
      domain(:odd_customers, &__MODULE__.odd_customers/0)

      rim(:orders, :customer, domain: :customers, keys: [customer_id: :id])
      owned(:orders, :lines, domain: :lines, keys: [id: :order_id], unique_by: [[:sku]])

      rim(:plain_orders, :customer,
        domain: :customers,
        keys: [customer_id: :id],
        where: %{name: "Bob"}
      )

      owned(:plain_orders, :lines, domain: :lines, keys: [id: :order_id], where: %{sku: "x"})

      rim(:odd_orders, :customer, domain: :odd_customers, keys: [customer_id: :id])
      owned(:odd_orders, :lines, domain: :odd_lines, keys: [id: :order_id])

      # An order that declares its lines, and their write limits, itself.
      def orders do
        Domains.orders()
        |> put_in([:source, :associations], %{
          lines: %{
            queryable: :lines,
            field: :lines,
            owner_key: :id,
            related_key: :order_id,
            cardinality: :many,
            conditions: [%{left: :day, op: :gte, right: :from_day}]
          }
        })
        |> put_in([:writes, :relationships], %{lines: %{allowed_ops: [:insert]}})
      end

      def lines, do: Map.put(Domains.lines(), :required_filters, [{"kind", "good"}])
      def odd_lines, do: Map.put(Domains.lines(), :required_filters, [{"kind", {:ne, "bad"}}])

      def customers do
        Domains.customers()
        |> put_in([:source, :source_schema], "main")
        |> Map.merge(%{required_filters: [{"active", true}], redact_fields: ["secret"]})
      end

      def odd_customers,
        do: Map.put(Domains.customers(), :required_filters, [{"name", {:ne, "Bob"}}])
    end

    setup %{session: session}, do: %{session: %{session | registry: ShopRegistry}}

    test "keep the table properties and redactions of a related domain", %{session: session} do
      {:ok, domain} = Registry.resolve(ShopRegistry, :orders)
      assert %{source_schema: "main", redact_fields: [:secret]} = domain.schemas.customer
      assert :ok = Selecto.DomainValidator.validate_domain(domain)

      query = session |> from(["id", "customer.secret"], :orders)
      assert {:error, _} = safely(fn -> Repo.rows(query) end)
    end

    test "leave redacted fields out of the default selection", %{session: session} do
      query = session |> Repo.from(:customers) |> Repo.order_by("id") |> Repo.limit(1)

      for load <- [
            &Repo.row/1,
            fn query -> with({:ok, c} <- Repo.as_cone(query), do: {:ok, c.value}) end
          ] do
        assert {:ok, %{"name" => "Ann"} = row} = load.(query)
        refute Map.has_key?(row, "secret")
      end
    end

    defp safely(fun) do
      fun.()
    rescue
      error -> {:error, error}
    end

    test "limit joins by the required filters of the related domain", %{session: session} do
      query = session |> from(~w(id customer.name), :orders) |> Repo.order_by("id")
      expected = [%{"name" => "Ann"}, %{"name" => "Ann"}, nil, nil]
      assert Enum.map(rows!(query), & &1["customer"]) == expected
      assert {:ok, cones} = Repo.as_cones(query)
      assert Enum.map(cones, &Cone.rim(&1, :customer)) == expected

      by_sku = fn sku ->
        session |> from(["id"], :plain_orders) |> Repo.where({"lines.kind", sku}) |> rows!()
      end

      assert by_sku.("bad") == []
      assert by_sku.("good") == [%{"id" => 1}]
    end

    test "refuse a join that a required filter cannot limit", %{session: session} do
      for query <- [
            from(session, ~w(id customer.name), :odd_orders),
            session |> from(["id"], :odd_orders) |> Repo.where({"lines.sku", "x"}),
            session |> from(["id"], :odd_orders) |> Repo.order_by("lines.sku"),
            from(session, [as({:max, "lines.sku"}, "last")], :odd_orders)
          ],
          load <- [&Repo.rows/1, &Repo.as_cones/1] do
        assert {:error, %Error{code: code}} = load.(query)
        assert code in [:repo_invalid_argument, :repo_query_not_updatable]
      end

      # The children's own domain applies the filter.
      assert {:ok, row} = session |> from(~w(id lines.sku), :odd_orders) |> Repo.find_row(1)
      assert Enum.map(row["lines"], & &1["sku"]) == ["x"]
    end

    test "take conditions as options and keep authored ones", %{session: session} do
      assert {:ok, row} =
               session |> from(~w(id lines.sku customer.name), :plain_orders) |> Repo.find_row(1)

      assert Enum.map(row["lines"], & &1["sku"]) == ["x"]
      assert row["customer"] == nil

      {:ok, domain} = Registry.resolve(ShopRegistry, :orders)
      assert [%{op: :gte}] = domain.source.associations.lines.conditions
      assert %{allowed_ops: [:insert], write: write} = domain.writes.relationships.lines
      assert write.unique_by == [[:sku]]
    end

    test "still check a new foreign key against the tenant", %{session: session} do
      assert {:ok, cone} =
               session |> from(~w(id customer_id customer.name), :orders) |> Repo.find_cone(1)

      assert {:error, %Error{}} = Repo.update_cone(cone, %{"customer_id" => 3}, session: session)
      assert {:error, %Error{}} = Repo.create_cone(session, :orders, %{code: "N", customer_id: 3})
      assert {:ok, updated} = Repo.update_cone(cone, %{"customer_id" => 4}, session: session)
      assert updated.value["customer_id"] == 4
    end

    test "refuse options and declarations they cannot keep" do
      for {macro, opts, message} <- [
            {:rim, [filters: []], ~r/unknown options \[:filters\]/},
            {:owned, [min_item: 1], ~r/unknown options \[:min_item\]/},
            {:rim, [where: %{active: false}], ~r/can match no row/}
          ] do
        name = Module.concat(__MODULE__, "Refused#{System.unique_integer([:positive])}")
        opts = [domain: :customers, keys: [customer_id: :id]] ++ opts

        Code.compile_quoted(
          quote do
            defmodule unquote(name) do
              use Selecto.Repo.Registry
              domain(:orders, &Domains.orders/0)
              domain(:customers, &ShopRegistry.customers/0)
              unquote(macro)(:orders, :customer, unquote(Macro.escape(opts)))
            end
          end
        )

        assert_raise ArgumentError, message, fn -> name.fetch_domain(:orders) end
      end
    end
  end
end
