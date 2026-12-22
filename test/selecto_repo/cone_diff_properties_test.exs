defmodule SelectoRepo.ConeDiffPropertiesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Selecto.Error
  alias Selecto.Repo.{Cone, Query, Session}
  alias Selecto.Repo.Cone.{Diff, Spec}

  defp sample_domain(opts \\ []) do
    rel_modes = Keyword.get(opts, :modes, [:delta, :append_only])
    rel_ops = Keyword.get(opts, :ops, [:insert, :update, :delete])
    row_rev = Keyword.get(opts, :row_revision, %{column: :version, required: true})

    item_domain = %{
      name: "order_items",
      source: %{
        source_table: "order_items",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :order_id, :sku, :quantity, :price, :internal_flag],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          order_id: %{type: :integer},
          sku: %{type: :string},
          quantity: %{type: :integer},
          price: %{type: :decimal},
          internal_flag: %{type: :string}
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
          sku: %{insertable: true, updatable: true, required_on: [:insert]},
          quantity: %{insertable: true, updatable: true, required_on: [:insert]},
          price: %{insertable: true, updatable: true},
          internal_flag: %{insertable: true, updatable: false},
          order_id: %{insertable: true, updatable: false},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}}
      }
    }

    %{
      name: "orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :customer_id, :status, :version, :internal_note],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          customer_id: %{type: :integer},
          status: %{type: :string},
          version: %{type: :integer},
          internal_note: %{type: :string}
        },
        associations: %{
          customer: %{
            queryable: :customer,
            field: :customer,
            owner_key: :customer_id,
            related_key: :id,
            cardinality: :one
          },
          items: %{
            queryable: :items,
            field: :items,
            owner_key: :id,
            related_key: :order_id,
            cardinality: :many
          },
          audit_logs: %{
            queryable: :audit_logs,
            field: :audit_logs,
            owner_key: :id,
            related_key: :order_id,
            cardinality: :many
          }
        }
      },
      schemas: %{
        customer: %{
          name: "customers",
          source_table: "customers",
          primary_key: :id,
          fields: [:id, :name, :tier],
          redact_fields: [],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            tier: %{type: :string}
          },
          associations: %{}
        },
        audit_logs: %{
          name: "audit_logs",
          source_table: "audit_logs",
          primary_key: :id,
          fields: [:id, :order_id, :message],
          redact_fields: [],
          columns: %{
            id: %{type: :integer},
            order_id: %{type: :integer},
            message: %{type: :string}
          },
          associations: %{}
        }
      },
      joins: %{customer: %{type: :left, name: "customers"}},
      writes: %{
        operations: %{
          insert: %{enabled: true, returning: :all},
          update: %{enabled: true, returning: :all},
          delete: %{enabled: true, returning: :none}
        },
        fields: %{
          status: %{insertable: true, updatable: true},
          version: %{insertable: true, updatable: true},
          internal_note: %{insertable: true, updatable: true},
          tenant_id: %{insertable: true, immutable: true, required_on: [:insert]}
        },
        scope: %{tenant: %{field: :tenant_id, required: true, satisfied_by: [:trusted_context]}},
        row_revision: row_rev,
        relationships: %{
          items: %{
            writable: true,
            cardinality: :many,
            ownership: :composition,
            domain: item_domain,
            parent_key: :id,
            child_key: :order_id,
            identity_fields: [:id],
            allowed_ops: rel_ops,
            write: %{modes: rel_modes}
          }
        }
      }
    }
  end

  defp build_cone(opts \\ []) do
    domain = sample_domain(opts)
    session = %Session{adapter: DummyAdapter, connection: :conn, tenant: %{tenant_id: 7}}

    query =
      Query.from(session, domain)
      |> Query.select(
        ~w(id status version customer.name items.id items.sku items.quantity items.price)
      )

    {:ok, spec} = Spec.build(domain, query, :cone)

    baseline =
      Keyword.get(opts, :baseline, %{
        "id" => 1,
        "status" => "open",
        "version" => 1,
        "customer" => %{"name" => "Acme"},
        "items" => [
          %{"id" => 10, "sku" => "BOLT", "quantity" => 2, "price" => Decimal.new("1.50")},
          %{"id" => 11, "sku" => "NUT", "quantity" => 5, "price" => Decimal.new("0.25")}
        ]
      })

    %Cone{
      domain_key: domain,
      domain: domain,
      spec: spec,
      id: 1,
      value: baseline,
      baseline: baseline,
      row_revision: "sr1_token_v1",
      updatable_relationships: spec.updatable_relationships
    }
  end

  property "an unedited echo of any loaded cone is always a no-op" do
    check all(
            status <- string(:alphanumeric, min_length: 1, max_length: 12),
            item_count <- integer(0..5),
            skus <-
              list_of(string(:alphanumeric, min_length: 1, max_length: 8), length: item_count),
            qtys <- list_of(integer(1..50), length: item_count)
          ) do
      items =
        Enum.zip([Enum.to_list(100..(100 + item_count - 1)//1), skus, qtys])
        |> Enum.map(fn {id, sku, qty} ->
          %{"id" => id, "sku" => sku, "quantity" => qty, "price" => Decimal.new("2.50")}
        end)

      baseline = %{
        "id" => 1,
        "status" => status,
        "version" => 1,
        "customer" => %{"name" => "Acme"},
        "items" => items
      }

      cone = build_cone(baseline: baseline)

      # Echo with string/float formatting variations on numeric fields
      echo = %{
        "id" => 1,
        "status" => status,
        "version" => "1",
        "customer" => %{"name" => "Acme"},
        "items" =>
          Enum.map(items, fn item ->
            Map.put(item, "price", "2.5")
          end)
      }

      assert {:ok, %Diff{noop?: true, root_changes: %{}, children: %{}}} =
               Diff.diff(cone, echo, if_match: "sr1_token_v1")
    end
  end

  property "omitting any non-empty subset of baseline children never produces a delete" do
    check all(
            count <- integer(1..6),
            drop_idx <- integer(0..(count - 1))
          ) do
      items =
        for i <- 0..(count - 1) do
          %{
            "id" => 100 + i,
            "sku" => "SKU-#{i}",
            "quantity" => i + 1,
            "price" => Decimal.new("1.00")
          }
        end

      baseline = %{
        "id" => 1,
        "status" => "open",
        "version" => 1,
        "customer" => %{"name" => "Acme"},
        "items" => items
      }

      cone = build_cone(baseline: baseline)
      subset = List.delete_at(items, drop_idx)

      assert {:error, %Error{code: :repo_child_omitted}} =
               Diff.diff(cone, %{"items" => subset}, if_match: "sr1_token_v1")
    end
  end

  describe "shared cone contract refusals" do
    test "refuses rim edits with :repo_relationship_not_writable and reason :rim_read_only" do
      cone = build_cone()

      assert {:error,
              %Error{code: :repo_relationship_not_writable, details: %{reason: :rim_read_only}}} =
               Diff.diff(cone, %{"customer" => %{"name" => "Hacked"}}, if_match: "sr1_token_v1")
    end

    test "refuses unselected relationships and unselected fields" do
      cone = build_cone()

      assert {:error, %Error{code: :repo_relationship_not_selected}} =
               Diff.diff(cone, %{"audit_logs" => []}, if_match: "sr1_token_v1")

      assert {:error, %Error{code: :repo_field_not_updatable, details: %{reason: :not_selected}}} =
               Diff.diff(cone, %{"internal_note" => "secret"}, if_match: "sr1_token_v1")
    end

    test "enforces append_only mode and delete restrictions" do
      cone = build_cone(modes: [:append_only])

      assert {:error,
              %Error{code: :repo_relationship_not_writable, details: %{reason: :mode_append_only}}} =
               Diff.diff(
                 cone,
                 %{"items" => %{"update" => [%{"id" => 10, "quantity" => 99}]}},
                 if_match: "sr1_token_v1"
               )

      assert {:error,
              %Error{code: :repo_relationship_not_writable, details: %{reason: :mode_append_only}}} =
               Diff.diff(
                 cone,
                 %{"items" => %{"delete" => [%{"id" => 10}]}},
                 if_match: "sr1_token_v1"
               )

      # Insert still allowed on append_only!
      assert {:ok, %Diff{noop?: false, children: %{"items" => %{create: [%{"sku" => "NEW"}]}}}} =
               Diff.diff(
                 cone,
                 %{"items" => %{"create" => [%{"sku" => "NEW", "quantity" => 1}]}},
                 if_match: "sr1_token_v1"
               )

      no_del_cone = build_cone(ops: [:insert, :update])

      assert {:error, %Error{code: :repo_relationship_delete_forbidden}} =
               Diff.diff(
                 no_del_cone,
                 %{"items" => %{"delete" => [%{"id" => 10}]}},
                 if_match: "sr1_token_v1"
               )
    end

    test "enforces row_revision_required (428) and stale_revision (412)" do
      cone = build_cone()

      assert {:error, %Error{code: :row_revision_required} = e1} =
               Diff.diff(cone, %{"status" => "closed"})

      assert Selecto.Repo.Error.http_status(e1) == 428

      assert {:error, %Error{code: :stale_revision} = e2} =
               Diff.diff(cone, %{"status" => "closed"}, if_match: "sr1_wrong")

      assert Selecto.Repo.Error.http_status(e2) == 412
    end

    test "static cone spec refuses group_by, distinct, aggregates, and to-many filters while rows accepts them" do
      domain = sample_domain()
      session = %Session{adapter: DummyAdapter, connection: :conn, tenant: %{tenant_id: 7}}

      q_agg =
        Query.from(session, domain)
        |> Query.select(["status", {:count, "id"}])
        |> Query.group_by("status")

      assert {:error, %Error{code: :repo_query_not_updatable}} = Spec.build(domain, q_agg, :cone)
      assert {:ok, _} = Spec.build(domain, q_agg, :rows)

      q_dist = Query.from(session, domain) |> Query.select(["id", "status"]) |> Query.distinct()
      assert {:error, %Error{code: :repo_query_not_updatable}} = Spec.build(domain, q_dist, :cone)

      q_to_many =
        Query.from(session, domain)
        |> Query.select(["id", "items.sku"])
        |> Query.where({"items.sku", "BOLT"})

      assert {:error,
              %Error{code: :repo_query_not_updatable, details: %{reason: :to_many_filter}}} =
               Spec.build(domain, q_to_many, :cone)

      assert {:ok, _} = Spec.build(domain, q_to_many, :rows)
    end
  end
end
