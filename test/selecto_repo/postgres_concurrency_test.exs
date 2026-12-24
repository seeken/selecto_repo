defmodule SelectoRepo.PostgresConcurrencyTest do
  use ExUnit.Case, async: false

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Session}
  alias SelectoDBPostgreSQL.Adapter
  alias SelectoDBPostgreSQL.Verification.ConnectionOptions

  @moduletag :postgres

  defmodule PgRegistry do
    use Selecto.Repo.Registry

    domain(:pg_discounts, %{
      name: "pg_discounts",
      source: %{
        source_table: "pg_discounts",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :label, :amount],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          label: %{type: :string},
          amount: %{type: :decimal}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    })

    domain(:pg_choices, %{
      name: "pg_choices",
      source: %{
        source_table: "pg_choices",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :group_id, :name, :sort_order, :discount_id],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          group_id: %{type: :integer},
          name: %{type: :string},
          sort_order: %{type: :integer},
          discount_id: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          name: %{insertable: true, updatable: true, required_on: [:insert]},
          sort_order: %{insertable: true, updatable: true},
          discount_id: %{insertable: true, updatable: true},
          group_id: %{insertable: true, updatable: false},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        }
      }
    })

    domain(:pg_groups, %{
      name: "pg_groups",
      source: %{
        source_table: "pg_groups",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :name, :version, :update_count],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          name: %{type: :string},
          version: %{type: :integer},
          update_count: %{type: :integer}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          name: %{insertable: true, updatable: true, required_on: [:insert]},
          version: %{insertable: true, updatable: true},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{
          tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}
        },
        row_revision: %{column: :version, required: true}
      }
    })

    rim(:pg_choices, :discount,
      domain: :pg_discounts,
      keys: [discount_id: :id]
    )

    owned(:pg_groups, :choices,
      domain: :pg_choices,
      keys: [id: :group_id],
      ops: [:insert, :update, :delete],
      modes: [:delta, :append_only]
    )
  end

  setup do
    schema = "selecto_repo_test_#{System.unique_integer([:positive])}"
    {:ok, conn_a} = Adapter.connect(ConnectionOptions.options())
    {:ok, conn_b} = Adapter.connect(ConnectionOptions.options())
    Process.unlink(conn_a)
    Process.unlink(conn_b)

    exec!(conn_a, "CREATE SCHEMA #{schema}")
    exec!(conn_a, "SET search_path TO #{schema}")
    exec!(conn_b, "SET search_path TO #{schema}")

    on_exit(fn ->
      if Process.alive?(conn_a) do
        _ = Adapter.execute(conn_a, "DROP SCHEMA IF EXISTS #{schema} CASCADE", [], [])
        GenServer.stop(conn_a)
      end

      if Process.alive?(conn_b), do: GenServer.stop(conn_b)
    end)

    exec!(conn_a, """
    CREATE TABLE pg_discounts (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      tenant_id integer NOT NULL,
      label text NOT NULL,
      amount numeric(10, 2) NOT NULL
    )
    """)

    exec!(conn_a, """
    CREATE TABLE pg_groups (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      tenant_id integer NOT NULL,
      name text NOT NULL,
      version integer NOT NULL DEFAULT 1,
      update_count integer NOT NULL DEFAULT 0
    )
    """)

    exec!(conn_a, """
    CREATE OR REPLACE FUNCTION #{schema}.bump_pg_group_updates()
    RETURNS trigger AS $$
    BEGIN
      NEW.update_count := OLD.update_count + 1;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """)

    exec!(conn_a, """
    CREATE TRIGGER trg_bump_pg_group_updates
    BEFORE UPDATE ON pg_groups
    FOR EACH ROW EXECUTE FUNCTION #{schema}.bump_pg_group_updates()
    """)

    exec!(conn_a, """
    CREATE TABLE pg_choices (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      tenant_id integer NOT NULL,
      group_id bigint NOT NULL REFERENCES pg_groups(id),
      name text NOT NULL,
      sort_order integer NOT NULL DEFAULT 0,
      discount_id bigint REFERENCES pg_discounts(id)
    )
    """)

    %{rows: [[disc_id]]} =
      exec!(
        conn_a,
        "INSERT INTO pg_discounts (tenant_id, label, amount) VALUES (7, 'VIP', 15.00) RETURNING id"
      )

    %{rows: [[group_id]]} =
      exec!(
        conn_a,
        "INSERT INTO pg_groups (tenant_id, name, version) VALUES (7, 'Meal Plan', 1) RETURNING id"
      )

    %{rows: [[choice_id]]} =
      exec!(
        conn_a,
        "INSERT INTO pg_choices (tenant_id, group_id, name, sort_order, discount_id) VALUES (7, $1, 'Standard', 1, NULL) RETURNING id",
        [group_id]
      )

    session_a =
      Session.new!(registry: PgRegistry, adapter: Adapter, connection: conn_a, tenant: 7)

    session_b =
      Session.new!(registry: PgRegistry, adapter: Adapter, connection: conn_b, tenant: 7)

    session_c =
      Session.new!(registry: PgRegistry, adapter: Adapter, connection: conn_b, tenant: 9)

    %{
      conn_a: conn_a,
      session_a: session_a,
      session_b: session_b,
      session_c: session_c,
      disc_id: disc_id,
      group_id: group_id,
      choice_id: choice_id
    }
  end

  defp exec!(conn, sql, params \\ []) do
    assert {:ok, res} = Adapter.execute(conn, sql, params, [])
    res
  end

  describe "a cone whose COMMIT fails" do
    # Needs the PostgreSQL server: what it does when a new choice commits.
    defp on_commit(conn, statement) do
      exec!(
        conn,
        "CREATE FUNCTION choices_commit() RETURNS trigger LANGUAGE plpgsql AS " <>
          "$$ BEGIN #{statement}; RETURN NULL; END $$"
      )

      exec!(
        conn,
        "CREATE CONSTRAINT TRIGGER at_commit AFTER INSERT ON pg_choices " <>
          "DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION choices_commit()"
      )
    end

    defp add_choice(session, group_id) do
      {:ok, cone} =
        session
        |> Repo.from(:pg_groups)
        |> Repo.select(~w(id name version choices.id choices.name))
        |> Repo.as_cone(group_id)

      Repo.update_cone(
        cone,
        %{"choices" => %{"create" => [%{"name" => "Vegan"}]}},
        session: session,
        if_match: cone.row_revision
      )
    end

    @tag :capture_log
    test "without an answer says that it may have been saved", ctx do
      on_commit(ctx.conn_a, "PERFORM pg_terminate_backend(pg_backend_pid())")

      assert {:error, %Error{code: :transaction_outcome_unknown} = error} =
               add_choice(ctx.session_b, ctx.group_id)

      assert Repo.Error.http_status(error) == 500

      assert Repo.Error.http_payload(error) == %{
               error: %{
                 code: "transaction_outcome_unknown",
                 message:
                   "The connection was lost while the write was being saved. It may have been saved.",
                 details: %{transaction_state: :unknown}
               }
             }
    end

    @tag :capture_log
    test "with a refusal is an ordinary failure", ctx do
      on_commit(ctx.conn_a, "RAISE EXCEPTION 'secret' USING ERRCODE = '23503'")
      assert {:error, error} = add_choice(ctx.session_b, ctx.group_id)
      refute error.code == :transaction_outcome_unknown
      refute inspect(error) =~ "secret"

      assert %{rows: [[1]]} = exec!(ctx.conn_a, "SELECT count(*) FROM pg_choices")
    end
  end

  test "two-session stale concurrency, child-only anchor without parent trigger, and cross-tenant refusal",
       %{
         conn_a: conn_a,
         session_a: session_a,
         session_b: session_b,
         session_c: session_c,
         disc_id: disc_id,
         group_id: group_id,
         choice_id: choice_id
       } do
    fields = ~w(id name version choices.id choices.name choices.sort_order choices.discount.label)

    # 1. Child-only anchor edit does NOT fire parent BEFORE UPDATE trigger
    assert {:ok, %Cone{} = cone_a} =
             session_a |> Repo.from(:pg_groups) |> Repo.select(fields) |> Repo.as_cone(group_id)

    assert {:ok, %Cone{} = cone_b} =
             session_b |> Repo.from(:pg_groups) |> Repo.select(fields) |> Repo.as_cone(group_id)

    assert {:ok, %Cone{} = after_child_only} =
             Repo.update_cone(
               cone_a,
               %{
                 "choices" => %{
                   "create" => [%{"name" => "Vegan", "sort_order" => 2, "discount_id" => disc_id}]
                 }
               },
               session: session_a,
               if_match: cone_a.row_revision
             )

    assert Enum.map(Cone.children(after_child_only, :choices), & &1["name"]) == [
             "Standard",
             "Vegan"
           ]

    # Parent trigger count is STILL 0!
    assert %{rows: [[0]]} =
             exec!(conn_a, "SELECT update_count FROM pg_groups WHERE id = $1", [group_id])

    # 2. Session A bumps parent version -> Session B's stale cone MUST fail closed with :stale_revision
    assert {:ok, %Cone{} = bumped} =
             Repo.update_cone(
               after_child_only,
               %{"name" => "Meal Plan v2", "version" => 2},
               session: session_a,
               if_match: after_child_only.row_revision
             )

    assert bumped.value["version"] == 2

    assert %{rows: [[1]]} =
             exec!(conn_a, "SELECT update_count FROM pg_groups WHERE id = $1", [group_id])

    # Session B tries a child-only edit with its old v1 token -> rejected with 412 :stale_revision!
    assert {:error, %Error{code: :stale_revision}} =
             Repo.update_cone(
               cone_b,
               %{
                 "choices" => %{
                   "update" => [%{"id" => choice_id, "name" => "Stale Overwrite"}]
                 }
               },
               session: session_b,
               if_match: cone_b.row_revision
             )

    # Confirm child was untouched after stale refusal
    assert {:ok, row} =
             session_a
             |> Repo.from(:pg_groups)
             |> Repo.select(fields)
             |> Repo.find_row_or_fail(group_id)

    assert Enum.map(row["choices"], & &1["name"]) == ["Standard", "Vegan"]

    # 3. Cross-tenant Session C (tenant 9) cannot read tenant 7's cone
    assert {:error, %Error{code: :repo_record_not_found}} =
             session_c |> Repo.from(:pg_groups) |> Repo.select(fields) |> Repo.as_cone(group_id)
  end
end
