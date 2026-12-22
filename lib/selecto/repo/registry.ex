defmodule Selecto.Repo.Registry do
  @moduledoc """
  Declarative domain registry for `Selecto.Repo`.

  Define each domain once, declare owned child compositions with `owned/3` and
  read-only to-one rims with `rim/3`, and let the registry expand them into
  standard Selecto `source.associations`, `schemas`, `joins`, and
  `writes.relationships` maps validated by `Selecto.configure/3`.

  ## Example

      defmodule MyApp.Repo do
        use Selecto.Repo.Registry

        domain :option_groups,  MyApp.Domains.OptionGroup
        domain :option_choices, MyApp.Domains.OptionChoice
        domain :discount_types, MyApp.Domains.DiscountType

        rim :option_choices, :discount_type,
          domain: :discount_types,
          keys: [discount_type_id: :discount_type_id]

        owned :option_groups, :choices,
          domain: :option_choices,
          keys: [group_id: :group_id],
          ops: [:insert, :update, :delete],
          modes: [:delta, :append_only],
          max_items: 200
      end
  """

  alias Selecto.Repo.Error

  defmacro __using__(_opts) do
    quote do
      import Selecto.Repo.Registry, only: [domain: 2, owned: 3, rim: 3]
      Module.register_attribute(__MODULE__, :selecto_repo_domains, accumulate: true)
      Module.register_attribute(__MODULE__, :selecto_repo_owned, accumulate: true)
      Module.register_attribute(__MODULE__, :selecto_repo_rims, accumulate: true)
      @before_compile Selecto.Repo.Registry
    end
  end

  defmacro domain(name, source) when is_atom(name) do
    quote do
      @selecto_repo_domains {unquote(name), unquote(source)}
    end
  end

  defmacro owned(parent, rel_name, opts) when is_atom(parent) and is_atom(rel_name) do
    quote do
      @selecto_repo_owned {unquote(parent), unquote(rel_name), unquote(opts)}
    end
  end

  defmacro rim(parent, rel_name, opts) when is_atom(parent) and is_atom(rel_name) do
    quote do
      @selecto_repo_rims {unquote(parent), unquote(rel_name), unquote(opts)}
    end
  end

  defmacro __before_compile__(env) do
    domains = Module.get_attribute(env.module, :selecto_repo_domains) |> Enum.reverse()
    owned = Module.get_attribute(env.module, :selecto_repo_owned) |> Enum.reverse()
    rims = Module.get_attribute(env.module, :selecto_repo_rims) |> Enum.reverse()

    quote do
      @doc false
      def __selecto_repo_raw__,
        do: %{
          domains: unquote(Macro.escape(domains)),
          owned: unquote(Macro.escape(owned)),
          rims: unquote(Macro.escape(rims))
        }

      @doc "Lists registered domain names."
      def domain_names, do: Enum.map(unquote(Macro.escape(domains)), &elem(&1, 0))

      @doc "Returns the expanded Selecto domain map for `name`."
      def fetch_domain(name) do
        Selecto.Repo.Registry.resolve(__MODULE__, name)
      end

      @doc "Returns the expanded Selecto domain map for `name`, raising on unknown domain."
      def domain!(name) do
        case fetch_domain(name) do
          {:ok, domain} -> domain
          {:error, error} -> raise error
        end
      end

      @doc "Returns host-bound creation fields declared via `bind_on_create:` for `{parent, rel}`."
      def bind_on_create(parent, rel) do
        Selecto.Repo.Registry.bind_on_create(__MODULE__, parent, rel)
      end

      @doc "Returns max_items cap declared via `max_items:` for `{parent, rel}`."
      def max_items(parent, rel) do
        Selecto.Repo.Registry.max_items(__MODULE__, parent, rel)
      end
    end
  end

  @doc false
  def resolve(registry_mod, name) when is_atom(registry_mod) do
    raw = registry_mod.__selecto_repo_raw__()
    key = normalize_name(name, raw.domains)

    case List.keyfind(raw.domains, key, 0) do
      nil ->
        Error.error(
          :repo_invalid_argument,
          "unknown repository domain #{inspect(name)}",
          %{domain: name}
        )

      {_key, _src} ->
        expand(raw, key, MapSet.new())
    end
  end

  @doc false
  def bind_on_create(registry_mod, parent, rel) when is_atom(registry_mod) do
    raw = registry_mod.__selecto_repo_raw__()
    parent_key = normalize_name(parent, raw.domains)

    case Enum.find(raw.owned, fn {p, r, _opts} ->
           p == parent_key and to_string(r) == to_string(rel)
         end) do
      {_, _, opts} -> opts |> Keyword.get(:bind_on_create, []) |> Enum.map(&to_string/1)
      nil -> []
    end
  end

  @doc false
  def max_items(registry_mod, parent, rel) when is_atom(registry_mod) do
    raw = registry_mod.__selecto_repo_raw__()
    parent_key = normalize_name(parent, raw.domains)

    case Enum.find(raw.owned, fn {p, r, _opts} ->
           p == parent_key and to_string(r) == to_string(rel)
         end) do
      {_, _, opts} -> Keyword.get(opts, :max_items)
      nil -> nil
    end
  end

  @doc false
  # The tenant column a domain declares, on its source or else in its write scope.
  def tenant_field(domain) do
    source = lenient_get(domain, :source)
    tenant = domain |> lenient_get(:writes) |> lenient_get(:scope) |> lenient_get(:tenant)

    # A tenant scope that names no field means Selecto's default tenant column.
    lenient_get(source, :tenant_field) || lenient_get(tenant, :field) ||
      lenient_get(tenant, :tenant_field) || if(tenant, do: :tenant_id)
  end

  defp lenient_get(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp lenient_get(_other, _key), do: nil

  @doc false
  # The domain as Selecto takes it. The cone diff enforces `bind_on_create` and
  # `max_items`: Selecto's write contract refuses the first as an unknown key, and
  # the second would make every preview need locked collection state.
  def engine_domain(%{writes: %{relationships: %{} = relationships}} = domain) do
    relationships =
      Map.new(relationships, fn
        {name, %{} = spec} ->
          spec = Map.drop(spec, [:bind_on_create, :max_items])

          case spec do
            %{domain: %{} = child} -> {name, %{spec | domain: engine_domain(child)}}
            _spec -> {name, spec}
          end

        other ->
          other
      end)

    put_in(domain, [:writes, :relationships], relationships)
  end

  def engine_domain(domain), do: domain

  defp expand(raw, key, visiting) do
    if MapSet.member?(visiting, key) do
      Error.error(
        :repo_invalid_argument,
        "circular registry domain reference for #{inspect(key)}"
      )
    else
      {_k, src} = List.keyfind(raw.domains, key, 0)
      base = load_base_domain(src)
      next_visiting = MapSet.put(visiting, key)

      with {:ok, with_rims} <- apply_rims(base, raw, key, next_visiting),
           {:ok, expanded} <- apply_owned(with_rims, raw, key, next_visiting) do
        {:ok, expanded}
      end
    end
  end

  defp load_base_domain(mod) when is_atom(mod) do
    if function_exported?(mod, :domain, 0),
      do: mod.domain(),
      else: raise(ArgumentError, "domain module #{inspect(mod)} must export domain/0")
  end

  defp load_base_domain(fun) when is_function(fun, 0), do: fun.()
  defp load_base_domain(%{} = map), do: map

  defp apply_rims(base, raw, parent_key, visiting) do
    raw.rims
    |> Enum.filter(fn {p, _rel, _opts} -> p == parent_key end)
    |> Enum.reduce_while({:ok, base}, fn {_p, rel, opts}, {:ok, acc} ->
      target_name = Keyword.fetch!(opts, :domain)
      [{owner_key, related_key}] = Keyword.fetch!(opts, :keys)
      join_type = Keyword.get(opts, :join_type, :left)

      case expand(raw, target_name, visiting) do
        {:ok, target_domain} ->
          target_source = target_domain.source
          schema_entry = build_schema_entry(target_source, target_domain)

          assoc_entry = %{
            queryable: rel,
            field: rel,
            owner_key: owner_key,
            related_key: related_key,
            cardinality: :one
          }

          join_entry = build_join_entry(rel, join_type, target_domain)

          updated =
            acc
            |> put_in([:source, :associations, rel], assoc_entry)
            |> update_in([:schemas], fn existing ->
              (existing || %{})
              |> merge_schemas!(Map.get(target_domain, :schemas) || %{}, parent_key)
              |> merge_schemas!(%{rel => schema_entry}, parent_key)
            end)
            |> update_in([:joins], &Map.put(&1 || %{}, rel, join_entry))

          {:cont, {:ok, updated}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp apply_owned(base, raw, parent_key, visiting) do
    raw.owned
    |> Enum.filter(fn {p, _rel, _opts} -> p == parent_key end)
    |> Enum.reduce_while({:ok, base}, fn {_p, rel, opts}, {:ok, acc} ->
      target_name = Keyword.fetch!(opts, :domain)
      [{parent_key_col, child_key_col}] = Keyword.fetch!(opts, :keys)
      ops = Keyword.get(opts, :ops, [:insert, :update, :delete])
      modes = Keyword.get(opts, :modes, [:delta, :append_only])
      cardinality = Keyword.get(opts, :cardinality, :many)
      identity_fields = Keyword.get(opts, :identity_fields)

      case expand(raw, target_name, visiting) do
        {:ok, child_domain} ->
          child_pk = child_domain.source.primary_key
          id_fields = identity_fields || [child_pk]

          rel_spec = %{
            writable: true,
            cardinality: cardinality,
            ownership: :composition,
            domain: child_domain,
            parent_key: parent_key_col,
            child_key: child_key_col,
            identity_fields: id_fields,
            allowed_ops: ops,
            write: %{modes: modes}
          }

          # Kept on the relationship so that every level of a cone finds them.
          rel_spec =
            Map.merge(rel_spec, Map.new(Keyword.take(opts, [:bind_on_create, :max_items])))

          assoc_entry = %{
            queryable: rel,
            field: rel,
            owner_key: parent_key_col,
            related_key: child_key_col,
            cardinality: cardinality
          }

          schema_entry = build_schema_entry(child_domain.source, child_domain)
          join_entry = build_join_entry(rel, :left, child_domain)

          updated =
            acc
            |> put_in([:source, :associations, rel], assoc_entry)
            |> update_in([:schemas], fn existing ->
              (existing || %{})
              |> merge_schemas!(Map.get(child_domain, :schemas) || %{}, parent_key)
              |> merge_schemas!(%{rel => schema_entry}, parent_key)
            end)
            |> update_in([:joins], &Map.put(&1 || %{}, rel, join_entry))
            |> update_in([:writes], fn writes ->
              w = writes || %{}
              rels = Map.put(Map.get(w, :relationships, %{}), rel, rel_spec)
              Map.put(w, :relationships, rels)
            end)

          {:cont, {:ok, updated}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp build_schema_entry(source, domain) do
    %{
      name: Map.get(domain, :name, to_string(source.source_table)),
      source_table: source.source_table,
      primary_key: source.primary_key,
      fields: source.fields,
      redact_fields: Map.get(source, :redact_fields, []),
      columns: source.columns,
      associations: Map.get(source, :associations, %{})
    }
    |> then(fn entry ->
      case tenant_field(domain) do
        nil -> entry
        field -> Map.put(entry, :tenant_field, field)
      end
    end)
  end

  # Schemas are shared by the whole domain tree under their relationship name, so
  # a second definition of a name would silently swap the table, tenant field and
  # redactions of the first.
  defp merge_schemas!(existing, added, parent_key) do
    Enum.reduce(added, existing, fn {name, schema}, acc ->
      case Enum.find(acc, fn {key, _schema} -> to_string(key) == to_string(name) end) do
        nil ->
          Map.put(acc, name, schema)

        {_key, ^schema} ->
          acc

        {_key, other} ->
          raise ArgumentError,
                "conflicting schema definitions for relationship #{inspect(name)} reached from " <>
                  "domain #{inspect(parent_key)}: it names both table " <>
                  "#{inspect(Map.get(other, :source_table))} and table " <>
                  "#{inspect(Map.get(schema, :source_table))}; give each relationship its own name"
      end
    end)
  end

  defp build_join_entry(rel, join_type, target_domain) do
    nested_joins = Map.get(target_domain, :joins, %{})

    base = %{
      type: join_type,
      name: Map.get(target_domain, :name, to_string(rel))
    }

    if map_size(nested_joins) > 0 do
      Map.put(base, :joins, nested_joins)
    else
      base
    end
  end

  defp normalize_name(name, _domains) when is_atom(name), do: name

  defp normalize_name(name, domains) when is_binary(name) do
    case Enum.find(domains, fn {k, _} -> Atom.to_string(k) == name end) do
      {k, _} -> k
      nil -> name
    end
  end

  defp normalize_name(other, _domains), do: other
end
