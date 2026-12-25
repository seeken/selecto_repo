defmodule SelectoRepo.OwnedAndReferencedSQLiteTest do
  use ExUnit.Case, async: false

  alias Selecto.Error
  alias Selecto.Repo
  alias Selecto.Repo.{Cone, Session}
  alias SelectoDBSQLite.Adapter

  defmodule EventDomains do
    def discount_types do
      %{
        name: "discount_types",
        source: %{
          source_table: "discount_type",
          primary_key: :discount_type_id,
          tenant_field: :event_id,
          fields: [:discount_type_id, :event_id, :discount_type_name, :discount_type_amount],
          redact_fields: [],
          columns: %{
            discount_type_id: %{type: :integer},
            event_id: %{type: :integer},
            discount_type_name: %{type: :string},
            discount_type_amount: %{type: :decimal}
          },
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }
    end

    def option_choices do
      %{
        name: "option_choices",
        source: %{
          source_table: "option_choices",
          primary_key: :choice_id,
          tenant_field: :event_id,
          fields: [
            :choice_id,
            :event_id,
            :group_id,
            :choice_name,
            :position,
            :discount_type_id
          ],
          redact_fields: [],
          columns: %{
            choice_id: %{type: :integer},
            event_id: %{type: :integer},
            group_id: %{type: :integer},
            choice_name: %{type: :string},
            position: %{type: :integer},
            discount_type_id: %{type: :integer}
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
            choice_name: %{insertable: true, updatable: true, required_on: [:insert]},
            position: %{insertable: true, updatable: true},
            discount_type_id: %{insertable: true, updatable: true},
            group_id: %{insertable: true, updatable: false},
            event_id: %{insertable: true, immutable: true, required_on: [:insert]}
          },
          scope: %{
            tenant: %{field: :event_id, required: true, satisfied_by: [:trusted_context]}
          }
        }
      }
    end

    def option_groups do
      %{
        name: "option_groups",
        source: %{
          source_table: "option_groups",
          primary_key: :group_id,
          tenant_field: :event_id,
          fields: [:group_id, :event_id, :group_name, :visible, :version],
          redact_fields: [],
          columns: %{
            group_id: %{type: :integer},
            event_id: %{type: :integer},
            group_name: %{type: :string},
            visible: %{type: :boolean},
            version: %{type: :integer}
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
            group_name: %{insertable: true, updatable: true, required_on: [:insert]},
            visible: %{insertable: true, updatable: true},
            version: %{insertable: true, updatable: true},
            event_id: %{insertable: true, immutable: true, required_on: [:insert]}
          },
          scope: %{
            tenant: %{field: :event_id, required: true, satisfied_by: [:trusted_context]}
          },
          row_revision: %{column: :version, required: true}
        }
      }
    end

    def shift_types do
      %{
        name: "shift_types",
        source: %{
          source_table: "shift_types",
          primary_key: :shift_type_id,
          tenant_field: :event_id,
          fields: [:shift_type_id, :event_id, :shift_type_name, :kind],
          redact_fields: [],
          columns: %{
            shift_type_id: %{type: :integer},
            event_id: %{type: :integer},
            shift_type_name: %{type: :string},
            kind: %{type: :string}
          },
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }
    end

    def crew_shifts do
      %{
        name: "crew_shifts",
        source: %{
          source_table: "shifts",
          primary_key: :unit_id,
          tenant_field: :event_id,
          fields: [
            :unit_id,
            :event_id,
            :parent_unit_id,
            :shift_type_id,
            :attendee_id,
            :unit_name,
            :capacity
          ],
          redact_fields: [],
          columns: %{
            unit_id: %{type: :integer},
            event_id: %{type: :integer},
            parent_unit_id: %{type: :integer},
            shift_type_id: %{type: :integer},
            attendee_id: %{type: :integer},
            unit_name: %{type: :string},
            capacity: %{type: :integer}
          },
          associations: %{}
        },
        schemas: %{},
        joins: %{},
        writes: %{
          operations: %{
            insert: %{enabled: true, returning: :all},
            update: %{enabled: true, returning: :all}
          },
          fields: %{
            unit_name: %{insertable: true, updatable: true, required_on: [:insert]},
            capacity: %{insertable: true, updatable: true},
            shift_type_id: %{insertable: true, updatable: false, required_on: [:insert]},
            attendee_id: %{insertable: true, updatable: false, required_on: [:insert]},
            parent_unit_id: %{insertable: true, updatable: false},
            event_id: %{insertable: true, immutable: true, required_on: [:insert]}
          },
          scope: %{
            tenant: %{field: :event_id, required: true, satisfied_by: [:trusted_context]}
          }
        }
      }
    end

    def crew_areas do
      %{
        name: "crew_areas",
        source: %{
          source_table: "areas",
          primary_key: :unit_id,
          tenant_field: :event_id,
          fields: [:unit_id, :event_id, :shift_type_id, :unit_name, :locked],
          redact_fields: [],
          columns: %{
            unit_id: %{type: :integer},
            event_id: %{type: :integer},
            shift_type_id: %{type: :integer},
            unit_name: %{type: :string},
            locked: %{type: :boolean}
          },
          associations: %{}
        },
        schemas: %{},
        joins: %{},
        writes: %{
          operations: %{
            insert: %{enabled: true, returning: :all},
            update: %{enabled: true, returning: :all}
          },
          fields: %{
            unit_name: %{insertable: true, updatable: true, required_on: [:insert]},
            locked: %{insertable: true, updatable: true},
            shift_type_id: %{insertable: true, updatable: false},
            event_id: %{insertable: true, immutable: true, required_on: [:insert]}
          },
          scope: %{
            tenant: %{field: :event_id, required: true, satisfied_by: [:trusted_context]}
          }
        }
      }
    end
  end

  defmodule EventRegistry do
    use Selecto.Repo.Registry

    domain(:discount_types, &EventDomains.discount_types/0)
    domain(:option_choices, &EventDomains.option_choices/0)
    domain(:option_groups, &EventDomains.option_groups/0)
    domain(:shift_types, &EventDomains.shift_types/0)
    domain(:crew_shifts, &EventDomains.crew_shifts/0)
    domain(:crew_areas, &EventDomains.crew_areas/0)

    rim(:option_choices, :discount_type,
      domain: :discount_types,
      keys: [discount_type_id: :discount_type_id],
      source_scope_key: :event_id,
      target_scope_key: :event_id
    )

    owned(:option_groups, :choices,
      domain: :option_choices,
      keys: [group_id: :group_id],
      ops: [:insert, :update, :delete],
      modes: [:delta, :append_only],
      max_items: 200
    )

    rim(:crew_areas, :shift_type,
      domain: :shift_types,
      keys: [shift_type_id: :shift_type_id]
    )

    owned(:crew_areas, :shifts,
      domain: :crew_shifts,
      keys: [unit_id: :parent_unit_id],
      ops: [:insert, :update],
      modes: [:delta, :append_only],
      bind_on_create: [:shift_type_id, :attendee_id]
    )
  end

  setup do
    {:ok, conn} = Adapter.connect(database: ":memory:", temp_store: :memory)
    on_exit(fn -> Exqlite.Sqlite3.close(conn) end)

    exec!(conn, "PRAGMA foreign_keys = ON")

    exec!(conn, """
    CREATE TABLE discount_type (
      discount_type_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      discount_type_name TEXT NOT NULL,
      discount_type_amount REAL NOT NULL
    )
    """)

    exec!(conn, """
    CREATE TABLE option_groups (
      group_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      group_name TEXT NOT NULL,
      visible INTEGER NOT NULL DEFAULT 1,
      version INTEGER NOT NULL DEFAULT 1
    )
    """)

    exec!(conn, """
    CREATE TABLE option_choices (
      choice_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      group_id INTEGER NOT NULL REFERENCES option_groups(group_id),
      choice_name TEXT NOT NULL,
      position INTEGER NOT NULL DEFAULT 0,
      discount_type_id INTEGER REFERENCES discount_type(discount_type_id)
    )
    """)

    exec!(conn, """
    CREATE TABLE shift_types (
      shift_type_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      shift_type_name TEXT NOT NULL,
      kind TEXT NOT NULL
    )
    """)

    exec!(conn, """
    CREATE TABLE areas (
      unit_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      shift_type_id INTEGER REFERENCES shift_types(shift_type_id),
      unit_name TEXT NOT NULL,
      locked INTEGER NOT NULL DEFAULT 0
    )
    """)

    exec!(conn, """
    CREATE TABLE shifts (
      unit_id INTEGER PRIMARY KEY AUTOINCREMENT,
      event_id INTEGER NOT NULL,
      parent_unit_id INTEGER NOT NULL REFERENCES areas(unit_id),
      shift_type_id INTEGER NOT NULL REFERENCES shift_types(shift_type_id),
      attendee_id INTEGER NOT NULL,
      unit_name TEXT NOT NULL,
      capacity INTEGER NOT NULL DEFAULT 1
    )
    """)

    # Seed event 7 and event 9
    exec!(
      conn,
      "INSERT INTO discount_type (discount_type_id, event_id, discount_type_name, discount_type_amount) VALUES (1, 7, 'XL Surcharge', 5.0)"
    )

    exec!(
      conn,
      "INSERT INTO option_groups (group_id, event_id, group_name, visible, version) VALUES (10, 7, 'T-Shirt Size', 1, 1)"
    )

    exec!(
      conn,
      "INSERT INTO option_groups (group_id, event_id, group_name, visible, version) VALUES (99, 9, 'Other Event Group', 1, 1)"
    )

    exec!(
      conn,
      "INSERT INTO option_choices (choice_id, event_id, group_id, choice_name, position, discount_type_id) VALUES (101, 7, 10, 'Medium', 1, NULL)"
    )

    exec!(
      conn,
      "INSERT INTO option_choices (choice_id, event_id, group_id, choice_name, position, discount_type_id) VALUES (102, 7, 10, 'XL', 2, 1)"
    )

    exec!(
      conn,
      "INSERT INTO shift_types (shift_type_id, event_id, shift_type_name, kind) VALUES (20, 7, 'Area', 'area')"
    )

    exec!(
      conn,
      "INSERT INTO shift_types (shift_type_id, event_id, shift_type_name, kind) VALUES (21, 7, 'Shift', 'shift')"
    )

    exec!(
      conn,
      "INSERT INTO areas (unit_id, event_id, shift_type_id, unit_name, locked) VALUES (50, 7, 20, 'Registration Desk', 0)"
    )

    exec!(
      conn,
      "INSERT INTO shifts (unit_id, event_id, parent_unit_id, shift_type_id, attendee_id, unit_name, capacity) VALUES (501, 7, 50, 21, 42, 'Friday Morning', 4)"
    )

    session = Session.new!(registry: EventRegistry, adapter: Adapter, connection: conn, tenant: 7)
    %{conn: conn, session: session}
  end

  defp exec!(conn, sql, params \\ []) do
    assert {:ok, res} = Adapter.execute(conn, sql, params, [])
    res
  end

  test "session fails closed when tenant is missing", %{conn: conn} do
    assert {:error, %Error{code: :repo_missing_tenant}} =
             Session.new(registry: EventRegistry, adapter: Adapter, connection: conn)
  end

  test "rows() returns plain nested maps with exact cone shape and NULL rims as nil", %{
    session: session
  } do
    fields = ~w(
      group_id group_name visible version
      choices.choice_id choices.choice_name choices.position
      choices.discount_type.discount_type_name choices.discount_type.discount_type_amount
    )

    assert {:ok, [row]} =
             session
             |> Repo.from(:option_groups)
             |> Repo.select(fields)
             |> Repo.order_by("group_id")
             |> Repo.rows()

    assert is_map(row) and not is_struct(row)
    assert row["group_id"] == 10
    assert row["group_name"] == "T-Shirt Size"
    assert [m_choice, xl_choice] = row["choices"]
    assert m_choice["choice_name"] == "Medium"
    assert m_choice["discount_type"] == nil
    assert xl_choice["choice_name"] == "XL"
    assert xl_choice["discount_type"]["discount_type_name"] == "XL Surcharge"

    # Cross-tenant row is invisible
    assert {:ok, nil} =
             session
             |> Repo.from(:option_groups)
             |> Repo.select(fields)
             |> Repo.find_row(99)

    # Read-only aggregate projection works on rows()
    assert {:ok, [agg_row]} =
             session
             |> Repo.from(:option_groups)
             |> Repo.select(["visible", {:count, "group_id"}])
             |> Repo.group_by("visible")
             |> Repo.rows()

    assert agg_row["count_group_id"] == 1
  end

  test "option_groups cone: preview, child-only anchor edit, full delta, and rim refusal", %{
    session: session
  } do
    fields = ~w(
      group_id group_name visible version
      choices.choice_id choices.choice_name choices.position choices.discount_type_id
      choices.discount_type.discount_type_name choices.discount_type.discount_type_amount
    )

    assert {:ok, %Cone{} = cone} =
             session
             |> Repo.from(:option_groups)
             |> Repo.select(fields)
             |> Repo.as_cone(10)

    assert cone.updatable_relationships == ["choices"]
    assert is_binary(cone.row_revision)

    # 1. Child-only delta uses anchor root (SELECT, zero UPDATE on option_groups!)
    child_only_edit = %{
      "choices" => %{
        "create" => [%{"choice_name" => "XXL", "position" => 3, "discount_type_id" => 1}],
        "update" => [%{"choice_id" => 101, "position" => 10}],
        "delete" => [%{"choice_id" => 102}]
      }
    }

    assert {:ok, plan} =
             Repo.prepare_update_cone(cone, child_only_edit,
               session: session,
               if_match: cone.row_revision
             )

    assert {:ok, preview} = Repo.preview(plan)
    assert [anchor_stmt | _] = preview.statements
    assert anchor_stmt.text =~ ~r/\ASELECT .* FROM "option_groups" WHERE /
    refute Enum.any?(preview.statements, &(&1.text =~ ~r/\AUPDATE "option_groups"/))

    assert {:ok, %Cone{} = updated} = Repo.execute(plan)
    names = Enum.map(Cone.children(updated, :choices), & &1["choice_name"])
    assert names == ["Medium", "XXL"]

    assert Enum.find(Cone.children(updated, :choices), &(&1["choice_name"] == "Medium"))[
             "position"
           ] == 10

    assert Enum.find(Cone.children(updated, :choices), &(&1["choice_name"] == "XXL"))[
             "discount_type"
           ]["discount_type_name"] == "XL Surcharge"

    # 2. Rim mutation fails closed
    assert {:error,
            %Error{code: :repo_relationship_not_writable, details: %{reason: :rim_read_only}}} =
             Repo.prepare_update_cone(
               updated,
               %{
                 "choices" => %{
                   "update" => [
                     %{"choice_id" => 101, "discount_type" => %{"discount_type_name" => "Spoof"}}
                   ]
                 }
               },
               session: session,
               if_match: updated.row_revision
             )
  end

  test "crew_areas cone: bind_on_create injection, spoofed bound-field refusal, delete refusal",
       %{
         session: session
       } do
    fields = ~w(
      unit_id unit_name locked
      shift_type.shift_type_name shift_type.kind
      shifts.unit_id shifts.unit_name shifts.capacity
    )

    assert {:ok, %Cone{} = cone} =
             session
             |> Repo.from(:crew_areas)
             |> Repo.select(fields)
             |> Repo.where({"shift_type.kind", "area"})
             |> Repo.as_cone(50)

    assert Cone.rim(cone, :shift_type)["kind"] == "area"

    # Client supplying host-bound field fails closed
    assert {:error,
            %Error{code: :repo_field_not_updatable, details: %{reason: :host_bound_field}}} =
             Repo.prepare_update_cone(
               cone,
               %{
                 "shifts" => %{
                   "create" => [
                     %{"unit_name" => "Spoof", "capacity" => 2, "shift_type_id" => 99}
                   ]
                 }
               },
               session: session,
               bind: %{shifts: %{shift_type_id: 21, attendee_id: 42}}
             )

    # Deleting a shift is forbidden by ops: [:insert, :update]
    assert {:error, %Error{code: :repo_relationship_delete_forbidden}} =
             Repo.prepare_update_cone(
               cone,
               %{"shifts" => %{"delete" => [%{"unit_id" => 501}]}},
               session: session
             )

    # Creating a shift with host-bound fields succeeds cleanly!
    assert {:ok, %Cone{} = updated} =
             Repo.update_cone(
               cone,
               %{
                 "unit_name" => "Main Registration Desk",
                 "shifts" => %{
                   "create" => [%{"unit_name" => "Saturday Morning", "capacity" => 6}],
                   "update" => [%{"unit_id" => 501, "capacity" => 5}]
                 }
               },
               session: session,
               bind: %{shifts: %{shift_type_id: 21, attendee_id: 42}}
             )

    assert updated.value["unit_name"] == "Main Registration Desk"
    shift_names = Enum.map(Cone.children(updated, :shifts), & &1["unit_name"])
    assert shift_names == ["Friday Morning", "Saturday Morning"]
  end

  test "Session.transaction/2 rolls back across multiple domains atomically", %{
    conn: conn,
    session: session
  } do
    assert {:error, %Error{}} =
             Repo.transaction(session, fn tx_session ->
               assert {:ok, _} =
                        Repo.create_cone(tx_session, :option_groups, %{
                          group_name: "Rolled Back Group",
                          visible: true,
                          version: 1
                        })

               # Trigger a governed write failure on a second domain in the same transaction
               {:ok, area_cone} =
                 tx_session
                 |> Repo.from(:crew_areas)
                 |> Repo.select(~w(unit_id unit_name shifts.unit_id shifts.unit_name))
                 |> Repo.as_cone(50)

               {:error, err} =
                 Repo.update_cone(
                   area_cone,
                   %{"shifts" => %{"delete" => [%{"unit_id" => 501}]}},
                   session: tx_session
                 )

               Selecto.rollback(tx_session.tx_engine, err)
             end)

    assert %{rows: [[1]]} = exec!(conn, "SELECT count(*) FROM option_groups WHERE event_id = 7")
  end
end
