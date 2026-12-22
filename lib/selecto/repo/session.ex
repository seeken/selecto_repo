defmodule Selecto.Repo.Session do
  @moduledoc """
  Request- or operation-scoped repository session.

  Carries the database adapter, connection, optional registry module, tenant
  scope (fail-closed unless `unscoped: true` is declared), and active
  transaction engine (when inside `transaction/2`).
  """

  alias Selecto.Repo.{Error, Registry}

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
  supplied or `unscoped: true` is explicitly passed.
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
  """
  @spec engine(t(), atom() | String.t() | map()) ::
          {:ok, Selecto.t()} | {:error, Selecto.Error.t()}
  def engine(%__MODULE__{} = session, domain_or_key) do
    with {:ok, domain} <- fetch_domain(session, domain_or_key),
         {:ok, base} <- configure_engine(session, domain) do
      scoped = apply_tenant(base, session)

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

  defp configure_engine(session, domain) do
    Selecto.configure(
      domain,
      session.connection,
      Keyword.put(session.opts, :adapter, session.adapter)
    )
  end

  defp apply_tenant(selecto, %__MODULE__{unscoped?: true}), do: selecto

  defp apply_tenant(selecto, %__MODULE__{tenant: tenant}) when is_map(tenant) do
    if has_tenant_field?(selecto.domain) do
      Selecto.with_tenant(selecto, tenant)
    else
      selecto
    end
  end

  defp has_tenant_field?(domain) do
    source = Map.get(domain, :source) || Map.get(domain, "source") || %{}
    writes = Map.get(domain, :writes) || Map.get(domain, "writes") || %{}
    scope = Map.get(writes, :scope) || Map.get(writes, "scope") || %{}

    not is_nil(Map.get(source, :tenant_field) || Map.get(source, "tenant_field")) or
      not is_nil(Map.get(scope, :tenant) || Map.get(scope, "tenant"))
  end

  defp normalize_tenant(nil), do: nil
  defp normalize_tenant(""), do: nil

  defp normalize_tenant(%{tenant_id: id} = map) when not is_nil(id) and id != "", do: map

  defp normalize_tenant(%{"tenant_id" => id} = map) when not is_nil(id) and id != "",
    do: Map.put(map, :tenant_id, id)

  defp normalize_tenant(%{} = map) when map_size(map) == 0, do: nil
  defp normalize_tenant(%{} = map), do: map

  defp normalize_tenant(scalar) when is_integer(scalar) or is_binary(scalar),
    do: %{tenant_id: scalar}

  defp normalize_tenant(_other), do: nil
end
