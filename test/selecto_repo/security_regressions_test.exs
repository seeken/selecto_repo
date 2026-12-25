defmodule SelectoRepo.SecurityRegressionsTest do
  @moduledoc """
  Regressions for the Wave 1 security audit (H1-H4, R5-R8, session redaction).
  Every database here is an in-memory SQLite connection.
  """
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Registry, Session}
  alias SelectoDBSQLite.Adapter

  defmodule Domains do
    @moduledoc false

    def build(name, pk, columns, opts \\ []) do
      tenant_field = Keyword.get(opts, :tenant_field)
      scope_field = Keyword.get(opts, :scope_field, tenant_field)

      source =
        %{
          source_table: Keyword.get(opts, :table, name),
          primary_key: pk,
          fields: Keyword.keys(columns),
          redact_fields: Keyword.get(opts, :redact_fields, []),
          columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
          associations: %{}
        }
        |> then(&if tenant_field, do: Map.put(&1, :tenant_field, tenant_field), else: &1)

      writes =
        %{
          operations: %{
            insert: %{enabled: true, returning: :all},
            update: %{enabled: true, returning: :all},
            delete: %{enabled: true, returning: :none}
          },
          fields:
            Map.new(Keyword.delete(columns, pk), fn {field, _type} ->
              if field in [tenant_field, scope_field],
                do: {field, %{insertable: true, immutable: true}},
                else: {field, %{insertable: true, updatable: true}}
            end)
        }
        |> then(fn writes ->
          if scope_field do
            Map.put(writes, :scope, %{
              tenant: %{field: scope_field, required: true, satisfied_by: [:trusted_context]}
            })
          else
            writes
          end
        end)
        |> then(fn writes ->
          case Keyword.get(opts, :revision) do
            nil -> writes
            column -> Map.put(writes, :row_revision, %{column: column, required: true})
          end
        end)

      %{name: name, source: source, schemas: %{}, joins: %{}, writes: writes}
    end

    def customers,
      do:
        build("customers", :id, [id: :integer, tenant_id: :integer, name: :string],
          tenant_field: :tenant_id
        )

    # Names its tenant in writes.scope.tenant too.
    def write_scoped_customers,
      do:
        build("customers", :id, [id: :integer, tenant_id: :integer, name: :string],
          tenant_field: :tenant_id,
          scope_field: :tenant_id
        )

    def orders,
      do:
        build(
          "orders",
          :id,
          [
            id: :integer,
            tenant_id: :integer,
            code: :string,
            status: :string,
            customer_id: :integer
          ],
          tenant_field: :tenant_id
        )

    def code_orders do
      put_in(orders(), [:writes, :operations, :upsert], %{
        enabled: true,
        conflict_targets: [[:code]]
      })
    end

    # The same table, with its tenant column left undeclared.
    def shared_orders,
      do:
        build("orders", :id,
          id: :integer,
          code: :string,
          status: :string,
          customer_id: :integer
        )

    def lines,
      do:
        build(
          "lines",
          :id,
          [
            id: :integer,
            tenant_id: :integer,
            order_id: :integer,
            order_code: :string,
            sku: :string,
            version: :integer
          ],
          tenant_field: :tenant_id,
          revision: :version
        )

    def options,
      do:
        build(
          "options",
          :id,
          [
            id: :integer,
            tenant_id: :integer,
            line_id: :integer,
            label: :string,
            approved_by: :string
          ],
          tenant_field: :tenant_id
        )

    def countries, do: build("countries", :id, id: :integer, name: :string)
    def shared_countries, do: put_in(countries(), [:writes, :scope], %{shared: true})
  end

  defmodule ShopRegistry do
    @moduledoc false
    use Selecto.Repo.Registry

    domain(:orders, &Domains.orders/0)
    domain(:shared_orders, &Domains.shared_orders/0)
    domain(:write_rim_orders, &Domains.orders/0)
    domain(:shared_write_rim_orders, &Domains.shared_orders/0)
    domain(:code_orders, &Domains.code_orders/0)
    domain(:lines, &Domains.lines/0)
    domain(:single_lines, &Domains.lines/0)
    domain(:options, &Domains.options/0)
    domain(:customers, &Domains.customers/0)
    domain(:write_scoped_customers, &Domains.write_scoped_customers/0)
    domain(:countries, &Domains.countries/0)
    domain(:shared_countries, &Domains.shared_countries/0)

    rim(:orders, :customer, domain: :customers, keys: [customer_id: :id])
    rim(:shared_orders, :customer, domain: :customers, keys: [customer_id: :id])

    rim(:write_rim_orders, :customer,
      domain: :write_scoped_customers,
      keys: [customer_id: :id]
    )

    rim(:shared_write_rim_orders, :customer,
      domain: :write_scoped_customers,
      keys: [customer_id: :id]
    )

    owned(:orders, :lines, domain: :lines, keys: [id: :order_id], max_items: 3)
    owned(:code_orders, :lines, domain: :lines, keys: [code: :order_code])

    owned(:single_lines, :option,
      domain: :options,
      keys: [id: :line_id],
      cardinality: :one,
      modes: [:replace_one],
      bind_on_create: [:approved_by]
    )

    owned(:lines, :options,
      domain: :options,
      keys: [id: :line_id],
      max_items: 2,
      bind_on_create: [:approved_by]
    )
  end

  setup do
    {:ok, conn} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Exqlite.Sqlite3.close(conn) end)

    for sql <- [
          "CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER, name TEXT)",
          "CREATE TABLE countries (id INTEGER PRIMARY KEY, name TEXT)",
          """
          CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, code TEXT UNIQUE,
            status TEXT, customer_id INTEGER)
          """,
          """
          CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER, order_id INTEGER,
            order_code TEXT, sku TEXT, version INTEGER NOT NULL DEFAULT 1)
          """,
          """
          CREATE TABLE options (id INTEGER PRIMARY KEY, tenant_id INTEGER, line_id INTEGER,
            label TEXT, approved_by TEXT)
          """,
          "INSERT INTO customers VALUES (1, 7, 'Mine'), (2, 9, 'Theirs')",
          "INSERT INTO countries VALUES (1, 'Iceland')",
          # Order 2 belongs to tenant 7 but points at a customer of tenant 9.
          """
          INSERT INTO orders VALUES (1, 7, 'A', 'open', 1), (2, 7, 'B', 'open', 2),
            (3, 9, 'C', 'open', 2)
          """,
          """
          INSERT INTO lines VALUES (10, 7, 1, 'A', 'BOLT', 1), (11, 7, 1, 'A', 'NUT', 1),
            (30, 9, 3, 'C', 'SECRET', 1)
          """,
          "INSERT INTO options VALUES (100, 7, 10, 'red', 'boss')"
        ],
        do: exec!(conn, sql)

    %{conn: conn, session: session(conn, tenant: 7)}
  end

  defp exec!(conn, sql) do
    assert {:ok, result} = Adapter.execute(conn, sql, [], [])
    result
  end

  defp session(conn, opts) do
    Session.new!([registry: ShopRegistry, adapter: Adapter, connection: conn] ++ opts)
  end

  defp cone!(session, domain, id, fields) do
    assert {:ok, %Cone{} = cone} =
             session |> Repo.from(domain) |> Repo.select(fields) |> Repo.as_cone(id)

    cone
  end

  defp ids(session, domain) do
    assert {:ok, rows} = session |> Repo.from(domain) |> Repo.select(["id"]) |> Repo.rows()
    rows |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  describe "H1: a session tenant must bind something" do
    test "maps that bind no tenant are refused", %{conn: conn} do
      for tenant <- [
            nil,
            "",
            "   ",
            %{},
            %{tenant_id: nil},
            %{tenant_id: ""},
            %{tenant_id: "  "},
            %{"tenant_id" => nil},
            %{tenant_id: [7]},
            %{tenant_id: true},
            %{user: 1},
            %{"user" => 1},
            %{prefix: nil},
            %{prefix: " "},
            %{required_filters: []},
            %{required_filters: nil},
            %{required_filters: [nil]},
            %{tenant_id: nil, prefix: "", required_filters: []},
            ~D[2026-01-01]
          ] do
        assert {:error, %Error{code: :repo_missing_tenant}} =
                 Session.new(
                   registry: ShopRegistry,
                   adapter: Adapter,
                   connection: conn,
                   tenant: tenant
                 ),
               "accepted #{inspect(tenant)}"
      end
    end

    test "maps that bind a tenant limit every read", %{conn: conn} do
      for tenant <- [
            7,
            %{tenant_id: 7},
            %{"tenant_id" => 7},
            %{tenant_id: 7, user: 1},
            %{required_filters: [{"tenant_id", 7}]},
            %{"required_filters" => [{"tenant_id", 7}]},
            %{tenant_id: nil, required_filters: [{"tenant_id", 7}]}
          ] do
        assert ids(session(conn, tenant: tenant), :orders) == [1, 2], inspect(tenant)
      end
    end

    test "a prefix binds a tenant", %{conn: conn} do
      assert {:ok, %Session{tenant: %{prefix: "tenant_a"}}} =
               Session.new(adapter: Adapter, connection: conn, tenant: %{prefix: "tenant_a"})
    end

    test "a hand-built session without a tenant reads nothing", %{conn: conn} do
      session = %Session{registry: ShopRegistry, adapter: Adapter, connection: conn}
      assert {:error, %Error{code: :missing_tenant_scope}} = Session.engine(session, :orders)
    end
  end

  describe "H2: rims never show another tenant's rows" do
    @rim_fields ~w(id customer.id customer.name)

    test "a rim that declares its tenant only in writes.scope.tenant is limited", %{
      session: session
    } do
      {:ok, domain} = Registry.resolve(ShopRegistry, :write_rim_orders)
      assert domain.schemas.customer.tenant_field == :tenant_id

      for domain_key <- [:orders, :write_rim_orders] do
        assert {:ok, [first, second]} =
                 session
                 |> Repo.from(domain_key)
                 |> Repo.select(@rim_fields)
                 |> Repo.order_by("id")
                 |> Repo.rows()

        assert first["customer"]["name"] == "Mine"
        assert second["customer"] == nil
      end
    end

    test "an untenanted root that reaches a tenant-owned schema is refused", %{session: session} do
      for domain_key <- [:shared_orders, :shared_write_rim_orders] do
        query = session |> Repo.from(domain_key) |> Repo.select(@rim_fields)
        assert {:error, %Error{code: :missing_tenant_scope} = error} = Repo.rows(query)
        assert Repo.Error.http_status(error) == 403
        assert {:error, %Error{code: :missing_tenant_scope}} = Repo.as_cones(query)
      end
    end

    test "a root whose writes name its tenant too reads its own rows", %{
      session: session
    } do
      assert ids(session, :write_scoped_customers) == [1]
    end

    test "shared roots and unscoped sessions still read", %{conn: conn, session: session} do
      assert ids(session, :countries) == [1]
      assert ids(session(conn, unscoped: true), :shared_orders) == [1, 2, 3]
    end

    test "a tenant session writes a shared root only where the domain says so", %{
      conn: conn,
      session: session
    } do
      attrs = %{"name" => "Norway"}

      assert {:error, %{type: :missing_tenant_scope}} =
               Repo.create_cone(session, :countries, attrs)

      cone = cone!(session, :countries, 1, ~w(id name))

      assert {:error, %{type: :missing_tenant_scope}} =
               Repo.update_cone(cone, %{"name" => "Changed"}, session: session)

      assert ids(session, :countries) == [1]
      assert {:ok, _row} = Repo.create_cone(session, :shared_countries, attrs)

      cone = cone!(session, :shared_countries, 1, ~w(id name))
      assert {:ok, _cone} = Repo.update_cone(cone, %{"name" => "Changed"}, session: session)

      unscoped = session(conn, unscoped: true)
      assert {:ok, _row} = Repo.create_cone(unscoped, :countries, %{"name" => "Chile"})
      assert ids(session, :countries) == [1, 2, 3]
    end

    test "trusted prefixes and required filters are kept on shared roots", %{conn: conn} do
      assert {:ok, engine} =
               Session.engine(session(conn, tenant: %{prefix: "tenant_a"}), :countries)

      assert Selecto.Tenant.tenant(engine).prefix == "tenant_a"

      filtered = session(conn, tenant: %{required_filters: [{"id", 2}]})
      assert ids(filtered, :countries) == []
    end
  end

  describe "H3: bind_on_create and max_items hold at every level" do
    @nested_fields ~w(id code lines.id lines.sku lines.options.id lines.options.label)

    defp create_options(rows),
      do: %{"lines" => %{"update" => [%{"id" => 10, "options" => %{"create" => rows}}]}}

    test "both are stored on the relationship and still configure", %{session: session} do
      {:ok, domain} = Registry.resolve(ShopRegistry, :orders)
      lines = domain.writes.relationships.lines
      assert lines.max_items == 3
      assert %{max_items: 2, bind_on_create: [:approved_by]} = options_spec(lines)
      assert {:ok, _engine} = Session.engine(session, :orders)
    end

    defp options_spec(lines), do: lines.domain.writes.relationships.options

    test "nested levels refuse client values for bound fields", %{session: session} do
      cone = cone!(session, :orders, 1, @nested_fields)

      assert {:error,
              %Error{code: :repo_field_not_updatable, details: %{reason: :host_bound_field}}} =
               Repo.prepare_update_cone(
                 cone,
                 create_options([%{"label" => "blue", "approved_by" => "me"}]),
                 session: session
               )
    end

    test "nested levels enforce max_items", %{session: session} do
      cone = cone!(session, :orders, 1, @nested_fields)
      edit = create_options([%{"label" => "blue"}, %{"label" => "green"}])

      assert {:error, %Error{code: :repo_invalid_argument, details: %{max_items: 2, actual: 3}}} =
               Repo.prepare_update_cone(cone, edit, session: session)
    end

    test "a nested create within the limits is written with its host value", %{
      conn: conn,
      session: session
    } do
      cone = cone!(session, :orders, 1, @nested_fields)

      # Selecto takes nested rows only under a child that changes itself.
      edit =
        put_in(
          create_options([%{"label" => "blue"}]),
          ["lines", "update", Access.at(0), "sku"],
          "SCREW"
        )

      assert {:ok, %Cone{}} =
               Repo.update_cone(cone, edit,
                 session: session,
                 bind: %{options: %{approved_by: "host"}}
               )

      assert %{rows: [["host", 10, 7]]} =
               exec!(
                 conn,
                 "SELECT approved_by, line_id, tenant_id FROM options WHERE label = 'blue'"
               )
    end

    test "create_cone refuses client values for bound fields at any depth and in any shape", %{
      conn: conn,
      session: session
    } do
      row = %{label: "blue", approved_by: "me"}

      for options <- [[row], %{create: [row]}, %{"create" => [row]}] do
        attrs = %{code: "N", lines: [%{sku: "S", options: options}]}

        assert {:error,
                %Error{code: :repo_field_not_updatable, details: %{reason: :host_bound_field}}} =
                 Repo.create_cone(session, :orders, attrs)
      end

      assert %{rows: [[0]]} = exec!(conn, "SELECT count(*) FROM orders WHERE code = 'N'")
    end

    test "create_cone enforces max_items at any depth", %{conn: conn, session: session} do
      lines = for n <- 1..4, do: %{sku: "S#{n}"}
      options = for n <- 1..3, do: %{label: "L#{n}"}

      for {lines, max} <- [
            {lines, 3},
            {%{create: lines}, 3},
            {[%{sku: "S", options: options}], 2}
          ] do
        assert {:error, %Error{code: :repo_invalid_argument, details: %{max_items: ^max}}} =
                 Repo.create_cone(session, :orders, %{code: "N", lines: lines})
      end

      assert %{rows: [[0]]} = exec!(conn, "SELECT count(*) FROM orders WHERE code = 'N'")
    end

    test "create_cone refuses payload shapes it cannot check", %{session: session} do
      row = %{sku: "S"}

      for lines <- [
            %{mode: :full_set, items: [row]},
            %{upsert: [row]},
            %{create: [row], update: [%{id: 10}]},
            [%{"$operation" => "upsert", "values" => row}],
            ["S"]
          ] do
        assert {:error, %Error{code: :repo_invalid_argument}} =
                 Repo.create_cone(session, :orders, %{code: "N", lines: lines}),
               inspect(lines)
      end

      assert {:error, %Error{code: :repo_invalid_argument}} =
               Repo.create_cone(session, :orders, %{
                 :code => "N",
                 :lines => [row],
                 "lines" => [row]
               })
    end

    test "a to-one child is checked, also inside a wrapper", %{conn: conn, session: session} do
      bound = %{label: "blue", approved_by: "me"}

      for value <- [bound, %{create: [bound]}] do
        assert {:error, %Error{details: %{reason: :host_bound_field}}} =
                 Repo.create_cone(session, :single_lines, %{sku: "S", option: value})
      end

      for wrapper <- [:value, :create, :set, :items, :upsert, "value"] do
        assert {:error, %Error{code: :repo_invalid_argument}} =
                 Repo.create_cone(session, :single_lines, %{sku: "S", option: %{wrapper => bound}})
      end

      assert {:ok, _line} =
               Repo.create_cone(session, :single_lines, %{sku: "S", option: %{label: "blue"}},
                 bind: %{option: %{approved_by: "host"}}
               )

      assert %{rows: [["host"]]} =
               exec!(conn, "SELECT approved_by FROM options WHERE label = 'blue'")
    end

    test "create_cone writes children with the host's bound values", %{
      conn: conn,
      session: session
    } do
      attrs = %{code: "N", lines: [%{sku: "S", options: [%{label: "blue"}]}]}

      assert {:ok, %{}} =
               Repo.create_cone(session, :orders, attrs, bind: %{options: %{approved_by: "host"}})

      assert %{rows: [["N", "S", "blue", "host", 7]]} =
               exec!(conn, """
               SELECT o.code, l.sku, p.label, p.approved_by, p.tenant_id FROM orders o
               JOIN lines l ON l.order_id = o.id JOIN options p ON p.line_id = l.id
               WHERE o.code = 'N'
               """)
    end
  end

  describe "H4: one relationship key names one schema" do
    defmodule StatusDomains do
      @moduledoc false
      def order_statuses,
        do: Domains.build("order_statuses", :id, id: :integer, label: :string)

      def customer_statuses,
        do:
          Domains.build("customer_statuses", :id, [id: :integer, label: :string, risk: :string],
            redact_fields: [:risk]
          )
    end

    defmodule ConflictRegistry do
      @moduledoc false
      use Selecto.Repo.Registry

      domain(:orders, &Domains.orders/0)
      domain(:customers, &Domains.customers/0)
      domain(:order_statuses, &StatusDomains.order_statuses/0)
      domain(:customer_statuses, &StatusDomains.customer_statuses/0)

      rim(:orders, :status_ref, domain: :order_statuses, keys: [status: :id])
      rim(:orders, :customer, domain: :customers, keys: [customer_id: :id])
      rim(:customers, :status_ref, domain: :customer_statuses, keys: [name: :id])
    end

    defmodule OwnedConflictRegistry do
      @moduledoc false
      use Selecto.Repo.Registry

      domain(:orders, &Domains.orders/0)
      domain(:lines, &Domains.lines/0)
      domain(:order_statuses, &StatusDomains.order_statuses/0)
      domain(:customer_statuses, &StatusDomains.customer_statuses/0)

      rim(:orders, :status_ref, domain: :order_statuses, keys: [status: :id])
      rim(:lines, :status_ref, domain: :customer_statuses, keys: [sku: :id])
      owned(:orders, :lines, domain: :lines, keys: [id: :order_id])
    end

    defmodule SharedTargetRegistry do
      @moduledoc false
      use Selecto.Repo.Registry

      domain(:orders, &Domains.orders/0)
      domain(:customers, &Domains.customers/0)
      domain(:order_statuses, &StatusDomains.order_statuses/0)

      rim(:orders, :status_ref, domain: :order_statuses, keys: [status: :id])
      rim(:orders, :customer, domain: :customers, keys: [customer_id: :id])
      rim(:customers, :status_ref, domain: :order_statuses, keys: [name: :id])
    end

    test "conflicting definitions raise" do
      for registry <- [ConflictRegistry, OwnedConflictRegistry] do
        assert_raise ArgumentError, ~r/status_ref/, fn -> registry.fetch_domain(:orders) end
      end
    end

    test "the same schema reached twice is no conflict" do
      assert {:ok, domain} = SharedTargetRegistry.fetch_domain(:orders)
      assert domain.schemas.status_ref.source_table == "order_statuses"
    end
  end

  describe "R5: child identity and revision" do
    @line_fields ~w(id code status lines.id lines.sku lines.version)

    test "a string id is matched, checked and written as the loaded id", %{session: session} do
      cone = cone!(session, :orders, 1, @line_fields)
      revision = cone.child_revisions[{["lines"], 10}]
      assert is_binary(revision)

      stale = %{"lines" => %{"update" => [%{"id" => "10", "$row_revision" => "sr1_old"}]}}

      assert {:error, %Error{code: :stale_revision}} =
               Repo.prepare_update_cone(cone, stale, session: session)

      stale = %{"lines" => %{"delete" => [%{"id" => "10", "$row_revision" => "sr1_old"}]}}

      assert {:error, %Error{code: :stale_revision}} =
               Repo.prepare_update_cone(cone, stale, session: session)

      edit = %{"lines" => %{"update" => [%{"id" => "10", "sku" => "SCREW"}]}}
      assert {:ok, plan} = Repo.prepare_update_cone(cone, edit, session: session)

      assert [%{"id" => 10, "sku" => "SCREW", "$row_revision" => ^revision}] =
               plan.diff.children["lines"].update

      assert {:ok, updated} = Repo.execute(plan)
      assert Enum.map(Cone.children(updated, :lines), & &1["sku"]) == ["SCREW", "NUT"]
    end

    test "a child changed since it was loaded is not overwritten or deleted", %{
      conn: conn,
      session: session
    } do
      cone = cone!(session, :orders, 1, @line_fields)
      exec!(conn, "UPDATE lines SET sku = 'NEWER', version = 2 WHERE id = 10")

      for delta <- [
            %{"update" => [%{"id" => 10, "sku" => "OLD"}]},
            %{"delete" => [%{"id" => 10}]}
          ] do
        assert {:error, %Error{code: :stale_revision}} =
                 Repo.update_cone(cone, %{"lines" => delta}, session: session)
      end

      assert %{rows: [["NEWER"]]} = exec!(conn, "SELECT sku FROM lines WHERE id = 10")
    end

    test "a child can be deleted by its string id", %{conn: conn, session: session} do
      cone = cone!(session, :orders, 1, @line_fields)

      assert {:ok, _cone} =
               Repo.update_cone(cone, %{"lines" => %{"delete" => ["11"]}}, session: session)

      assert %{rows: [[0]]} = exec!(conn, "SELECT count(*) FROM lines WHERE id = 11")
    end
  end

  test "R6: a write that changes a filtered field still reloads its cone", %{session: session} do
    assert {:ok, %Cone{} = cone} =
             session
             |> Repo.from(:orders)
             |> Repo.select(~w(id status))
             |> Repo.where({"status", "open"})
             |> Repo.as_cone(1)

    assert {:ok, updated} = Repo.update_cone(cone, %{"status" => "closed"}, session: session)
    assert updated.value["status"] == "closed"
  end

  describe "R7: children keyed by a parent field other than its primary key" do
    test "are loaded without that field being selected", %{session: session} do
      query = session |> Repo.from(:code_orders) |> Repo.select(~w(id lines.id lines.sku))

      assert {:ok, row} = Repo.find_row(query, 1)
      assert Enum.map(row["lines"], & &1["sku"]) == ["BOLT", "NUT"]
      assert Map.keys(row) |> Enum.sort() == ["id", "lines"]
      assert row["lines"] |> hd() |> Map.keys() |> Enum.sort() == ["id", "sku"]

      assert {:ok, cone} = Repo.find_cone(query, 1)
      assert cone.value == row

      # The link field stays outside the write boundary.
      assert {:error, %Error{code: :repo_field_not_updatable}} =
               Repo.prepare_update_cone(cone, %{"code" => "Z"}, session: session)
    end

    test "the parent code is a conflict target on its own" do
      assert {:ok, domain} = Registry.resolve(ShopRegistry, :code_orders)
      assert [:code] in SelectoUpdato.WriteContract.conflict_targets(domain, :upsert)
    end

    test "nested writes require the primary key and keep the parent tenant", %{
      session: session,
      conn: conn
    } do
      cone = cone!(session, :code_orders, 1, ~w(id code lines.id lines.sku))
      edit = fn id -> %{"lines" => %{"update" => [%{"id" => id, "sku" => "SCREW"}]}} end

      assert {:error, %Error{code: :repo_unknown_child_identity}} =
               Repo.update_cone(cone, edit.(30), session: session)

      # The nested writer currently binds children only to the primary key.
      assert {:error, %Error{code: :invalid_domain, details: %{parent_key: :code}}} =
               Repo.update_cone(cone, edit.(10), session: session)

      assert %{rows: [["BOLT"], ["NUT"], ["SECRET"]]} =
               exec!(conn, "SELECT sku FROM lines ORDER BY id")

      by_id = cone!(session, :orders, 1, ~w(id code lines.id lines.sku))
      assert {:ok, updated} = Repo.update_cone(by_id, edit.(10), session: session)
      assert Enum.map(Cone.children(updated, :lines), & &1["sku"]) == ["SCREW", "NUT"]
      assert %{rows: [["SECRET"]]} = exec!(conn, "SELECT sku FROM lines WHERE tenant_id = 9")
    end

    test "keep that field when it was selected", %{session: session} do
      query = session |> Repo.from(:code_orders) |> Repo.select(~w(id code lines.sku))
      assert {:ok, %{"code" => "A", "lines" => [_, _]}} = Repo.find_row(query, 1)
    end
  end

  test "R8: duplicate and unknown ids in a flat list are structured errors", %{session: session} do
    cone = cone!(session, :orders, 1, ~w(id lines.id lines.sku))

    for {rows, code} <- [
          {[%{"id" => 10}, %{"id" => "10"}], :repo_duplicate_identity},
          {[%{"id" => 10}, %{"id" => 30}], :repo_unknown_child_identity},
          {[%{"id" => 10}, %{"id" => %{"x" => 1}}], :repo_unknown_child_identity},
          {["10"], :repo_invalid_argument}
        ] do
      assert {:error, %Error{code: ^code}} =
               Repo.prepare_update_cone(cone, %{"lines" => rows}, session: session)
    end
  end

  test "inspecting a session shows no connection or options" do
    session =
      Session.new!(
        adapter: Adapter,
        connection: %{password: "hunter2"},
        tenant: 7,
        token: "s3cret"
      )

    for term <- [session, Repo.from(session, :orders)] do
      text = inspect(term)
      refute text =~ "hunter2"
      refute text =~ "s3cret"
      assert text =~ "tenant_id: 7"
    end
  end

  test "inspecting a session inside a transaction shows no connection", %{
    conn: conn,
    session: session
  } do
    assert {:ok, text} = Repo.transaction(session, :orders, &inspect/1)
    refute text =~ inspect(conn)
  end
end
