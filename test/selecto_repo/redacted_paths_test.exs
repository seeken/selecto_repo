defmodule SelectoRepo.RedactedPathsTest do
  # A domain's own `redact_fields` withhold a joined field on the path they name,
  # also where the registry reads that domain under another one.
  use ExUnit.Case, async: true

  alias Selecto.Repo.Registry
  alias SelectoDBSQLite.Adapter

  defmodule Domains do
    @moduledoc false
    def regions, do: domain("regions", id: :integer, label: :string)

    def customers do
      "customers"
      |> domain(id: :integer, name: :string, region_id: :integer)
      |> Map.put(:redact_fields, ["region.label"])
    end

    def orders, do: domain("orders", id: :integer, customer_id: :integer, region_id: :integer)

    defp domain(name, columns) do
      %{
        name: name,
        source: %{
          source_table: name,
          primary_key: :id,
          fields: Keyword.keys(columns),
          redact_fields: [],
          columns: Map.new(columns, fn {field, type} -> {field, %{type: type}} end),
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }
    end
  end

  defmodule Shop do
    @moduledoc false
    use Selecto.Repo.Registry

    domain(:regions, &Domains.regions/0)
    domain(:customers, &Domains.customers/0)
    domain(:orders, &Domains.orders/0)

    rim(:customers, :region, domain: :regions, keys: [region_id: :id])
    rim(:orders, :customer, domain: :customers, keys: [customer_id: :id])
    rim(:orders, :region, domain: :regions, keys: [region_id: :id])
  end

  test "a path stays withheld under the domain that reads its relation" do
    {:ok, customers} = Registry.resolve(Shop, :customers)
    refute readable?(customers, "region.label")
    assert readable?(customers, "region.id")

    {:ok, orders} = Registry.resolve(Shop, :orders)
    refute readable?(orders, "customer.region.label")
    assert readable?(orders, "customer.region.id")
    assert readable?(orders, "customer.name")
    assert readable?(orders, "region.label")
  end

  defp readable?(domain, field) do
    {:ok, db} = Adapter.connect(database: ":memory:")

    domain
    |> Selecto.configure!(db, adapter: Adapter)
    |> Selecto.available_fields()
    |> is_map_key(field)
  end
end
