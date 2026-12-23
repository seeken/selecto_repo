defmodule Selecto.Repo.Session do
  @moduledoc """
  Request- or operation-scoped repository session.

  Carries the database adapter, connection, optional registry module, tenant
  scope (fail-closed unless `unscoped: true` is declared), and active
  transaction engine (when inside `transaction/2`).
  """

  alias Selecto.Repo.{Error, Registry}

  # `tx_engine` holds the connection as well.
  @derive {Inspect, except: [:connection, :opts, :tx_engine]}

  @type t :: %__MODULE__{
          registry: module() | nil,
          adapter: module(),
          connection: term(),
          tenant: map() | nil,
          unscoped?: boolean(),
          tx_engine: Selecto.t() | nil,
          opts: keyword()
        }

  @enforce_keys [:adapter, :connection]
  defstruct [
    :registry,
    :adapter,
    :connection,
    :tenant,
    unscoped?: false,
    tx_engine: nil,
    opts: []
  ]

  @doc """
  Create a tenant-scoped session.

  Fails closed with `:repo_missing_tenant` unless a valid `:tenant` context is
  supplied or `unscoped: true` is explicitly passed. A context is a tenant id
  (an integer or nonblank string), or a map that binds at least one of a
  `tenant_id`, a `prefix`, or a non-empty list of `required_filters`.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, Selecto.Error.t()}
  def new(opts) when is_list(opts) do
    adapter = Keyword.get(opts, :adapter)
    connection = Keyword.get(opts, :connection)
    registry = Keyword.get(opts, :registry)
    unscoped? = Keyword.get(opts, :unscoped, false) == true
    tenant = normalize_tenant(Keyword.get(opts, :tenant))

    cond do
      not is_atom(adapter) or is_nil(adapter) ->
        Error.error(:repo_invalid_argument, "session requires an :adapter module")

      is_nil(connection) ->
        Error.error(:repo_invalid_argument, "session requires a :connection")

      not unscoped? and is_nil(tenant) ->
        Error.error(
          :repo_missing_tenant,
          "session requires a tenant context unless unscoped: true is set",
          %{reason: :missing_tenant}
        )

      true ->
        {:ok,
         %__MODULE__{
           registry: registry,
           adapter: adapter,
           connection: connection,
           tenant: tenant,
           unscoped?: unscoped?,
           opts: Keyword.drop(opts, [:adapter, :connection, :registry, :tenant, :unscoped])
         }}
    end
  end

  @doc "Same as `new/1`, raising `Selecto.Error` on refusal."
  @spec new!(keyword()) :: t()
  def new!(opts) do
    case new(opts) do
      {:ok, session} -> session
      {:error, error} -> raise error
    end
  end

  @doc "Resolves a domain key (via registry) or returns a raw domain map."
  @spec fetch_domain(t(), atom() | String.t() | map()) ::
          {:ok, map()} | {:error, Selecto.Error.t()}
  def fetch_domain(%__MODULE__{}, %{} = domain), do: {:ok, domain}

  def fetch_domain(%__MODULE__{registry: nil}, key) do
    Error.error(
      :repo_invalid_argument,
      "cannot resolve domain #{inspect(key)} without a registry",
      %{domain: key}
    )
  end

  def fetch_domain(%__MODULE__{registry: registry}, key) do
    Registry.resolve(registry, key)
  end

  @doc """
  Configures a `%Selecto{}` engine for `domain_or_key` bound to this session's
  tenant scope and active transaction (via `Selecto.join_transaction/2`).

  A tenant session refuses, with `:missing_tenant_scope`, a domain whose root
  declares no tenant field but whose associations reach a tenant-owned schema:
  nothing on that root could limit the joined rows to the tenant.

  Pass `:write` as `mode` for an engine that writes. A foreign key written there
  has to name a row of the tenant, whatever condition its rim is read with. A tenant
  session writes a root without a tenant field only if its domain has
  `writes: %{scope: %{shared: true}}`.
  """
  @spec engine(t(), atom() | String.t() | map(), :read | :write) ::
          {:ok, Selecto.t()} | {:error, Selecto.Error.t()}
  def engine(%__MODULE__{} = session, domain_or_key, mode \\ :read) do
    with {:ok, domain} <- fetch_domain(session, domain_or_key),
         {:ok, base} <- configure_engine(session, domain, mode),
         {:ok, scoped} <- apply_tenant(base, session, mode) do
      case session.tx_engine do
        nil -> {:ok, scoped}
        tx_engine -> Selecto.join_transaction(scoped, tx_engine)
      end
    end
  end

  @doc """
  Runs `fun.(tx_session)` inside an atomic database transaction.

  Every domain engine created from `tx_session` joins the active transaction via
  `Selecto.join_transaction/2`, so failures on any domain roll back the whole
  transaction.
  """
  @spec transaction(t(), atom() | String.t() | map(), (t() -> term())) ::
          {:ok, term()} | {:error, Selecto.Error.t()}
  def transaction(%__MODULE__{tx_engine: %Selecto{}} = session, _anchor_domain, fun)
      when is_function(fun, 1) do
    {:ok, fun.(session)}
  end

  def transaction(%__MODULE__{} = session, anchor_domain, fun) when is_function(fun, 1) do
    with {:ok, anchor} <- engine(session, anchor_domain) do
      Selecto.transaction(anchor, fn tx_engine ->
        fun.(%{session | tx_engine: tx_engine})
      end)
    end
  end

  @doc "Runs `fun.(tx_session)` using the registry's first domain as the transaction anchor."
  @spec transaction(t(), (t() -> term())) :: {:ok, term()} | {:error, Selecto.Error.t()}
  def transaction(%__MODULE__{registry: registry} = session, fun)
      when not is_nil(registry) and is_function(fun, 1) do
    case registry.domain_names() do
      [first | _] ->
        transaction(session, first, fun)

      [] ->
        Error.error(:repo_invalid_argument, "registry defines no domains for transaction")
    end
  end

  defp configure_engine(session, domain, mode) do
    Selecto.configure(
      Registry.engine_domain(domain, mode),
      session.connection,
      Keyword.put(session.opts, :adapter, session.adapter)
    )
  end

  defp apply_tenant(selecto, %__MODULE__{unscoped?: true}, _mode), do: {:ok, selecto}

  defp apply_tenant(selecto, %__MODULE__{tenant: tenant}, mode) when is_map(tenant) do
    cond do
      has_tenant_field?(selecto.domain) ->
        {:ok, Selecto.with_tenant(selecto, tenant)}

      # Selecto refuses the write unless the domain says that all tenants share the
      # table, and limits its children and references by the tenant.
      mode == :write and is_nil(bound_prefix(tenant)) ->
        {:ok, Selecto.with_tenant(selecto, tenant)}

      # A prefix routes every relation to the tenant's own schema. Without one,
      # an untenanted root has no column that could limit what it joins.
      is_nil(bound_prefix(tenant)) and reaches_tenant_schema?(selecto.domain) ->
        Error.error(
          :missing_tenant_scope,
          "domain #{inspect(Map.get(selecto.domain, :name))} declares no tenant field but reaches " <>
            "a tenant-owned schema; declare source.tenant_field on it or use an unscoped session",
          %{reason: :tenant_schema_reached_from_untenanted_root}
        )

      true ->
        {:ok, apply_shared_scope(selecto, tenant)}
    end
  end

  defp apply_tenant(_selecto, %__MODULE__{}, _mode) do
    Error.error(:missing_tenant_scope, "session has no tenant context and is not unscoped")
  end

  # A shared root has no tenant column for the tenant id, but the prefix and the
  # required filters of a trusted context still bound it.
  defp apply_shared_scope(selecto, tenant) do
    scope =
      %{prefix: bound_prefix(tenant), required_filters: bound_filters(tenant)}
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    if scope == %{}, do: selecto, else: Selecto.with_tenant(selecto, scope)
  end

  defp has_tenant_field?(domain), do: not is_nil(Registry.tenant_field(domain))

  defp reaches_tenant_schema?(domain) do
    source = Map.get(domain, :source) || Map.get(domain, "source") || %{}
    schemas = Map.get(domain, :schemas) || Map.get(domain, "schemas") || %{}

    # Schemas are looked up by name, as Selecto itself resolves `queryable`.
    schemas = Map.new(schemas, fn {name, schema} -> {to_string(name), schema} end)
    tenant_schema_reached?(associated(source), schemas, MapSet.new())
  end

  defp tenant_schema_reached?([], _schemas, _seen), do: false

  defp tenant_schema_reached?([name | rest], schemas, seen) do
    schema = Map.get(schemas, name) || %{}

    cond do
      MapSet.member?(seen, name) -> tenant_schema_reached?(rest, schemas, seen)
      not is_nil(Registry.tenant_field(%{source: schema})) -> true
      true -> tenant_schema_reached?(associated(schema) ++ rest, schemas, MapSet.put(seen, name))
    end
  end

  defp associated(relation) do
    associations = Map.get(relation, :associations) || Map.get(relation, "associations") || %{}

    for {name, association} <- associations do
      to_string(Map.get(association, :queryable) || Map.get(association, "queryable") || name)
    end
  end

  # Keeps only contexts that bind something: a map that merely names a user, or
  # whose tenant id is nil, would leave every query unlimited.
  defp normalize_tenant(%Decimal{} = id), do: %{tenant_id: id}
  defp normalize_tenant(%_struct{}), do: nil

  defp normalize_tenant(%{} = map) do
    id = context_value(map, :tenant_id)

    cond do
      tenant_id?(id) -> Map.put(map, :tenant_id, id)
      not is_nil(id) and not blank?(id) -> nil
      bound_prefix(map) || bound_filters(map) != [] -> Map.drop(map, [:tenant_id, "tenant_id"])
      true -> nil
    end
  end

  defp normalize_tenant(scalar), do: if(tenant_id?(scalar), do: %{tenant_id: scalar})

  defp tenant_id?(id) when is_binary(id), do: not blank?(id)
  defp tenant_id?(id) when is_atom(id), do: not is_nil(id) and not is_boolean(id)
  defp tenant_id?(%Decimal{}), do: true
  defp tenant_id?(id), do: is_integer(id)

  defp blank?(value), do: is_binary(value) and String.trim(value) == ""

  defp bound_prefix(tenant) do
    prefix = context_value(tenant, :prefix)
    if is_binary(prefix) and not blank?(prefix), do: prefix
  end

  defp bound_filters(tenant) do
    tenant |> context_value(:required_filters) |> List.wrap() |> Enum.filter(&is_tuple/1)
  end

  defp context_value(map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end
end
