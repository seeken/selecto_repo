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

  ## Relationship options

  Both macros take `:domain`, `:keys` and the conditions of a Selecto
  association: `:where`, `:conditions`, `:source_scope_key` and
  `:target_scope_key`. `rim/3` also takes `:join_type`, and `owned/3` takes
  `:ops`, `:modes`, `:cardinality`, `:identity_fields`, `:bind_on_create`,
  `:min_items`, `:max_items` and `:unique_by`. Any other option raises
  `ArgumentError` when the domain is resolved.

  A domain may already declare the association, join or write relationship that a
  macro names. What it declares there is kept, unless the macro sets the same
  property; keys and cardinality have to agree.

  ## Related domains

  A related domain is read with its own table, schema, tenant field, redactions
  and `required_filters`. Equality filters on its own fields limit every join to
  it. A query that joins a domain with any other required filter is refused with
  `:repo_invalid_argument`; loading owned children is not such a query, as they
  are read through their own domain.
  """

  alias Selecto.Domain.Redaction
  alias Selecto.Repo.Error

  @association_opts [:where, :conditions, :source_scope_key, :target_scope_key]
  @rim_opts [:domain, :keys, :join_type | @association_opts]
  @bound_opts [:min_items, :max_items, :unique_by]
  @owned_opts [:domain, :keys, :ops, :modes, :cardinality, :identity_fields, :bind_on_create] ++
                @bound_opts ++ @association_opts

  # Marks on an association, taken off before Selecto sees it.
  @condition_mark :selecto_repo_condition
  @unlimited_mark :selecto_repo_unlimited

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
  # The domain as Selecto takes it. The cone layer enforces `bind_on_create` and
  # `max_items`: Selecto's write contract refuses the first as an unknown key, and
  # the second would make every preview need locked collection state.
  #
  # For `:write` a rim loses the condition the registry gave it. Selecto takes a
  # conditional association for a lookup and would not check that a new foreign key
  # names a row of the tenant.
  def engine_domain(domain, mode \\ :read) when mode in [:read, :write] do
    domain
    |> update_present([:source], &engine_relation(&1, mode))
    |> update_present([:schemas], fn schemas ->
      Map.new(schemas, fn {name, schema} -> {name, engine_relation(schema, mode)} end)
    end)
    |> update_present([:writes, :relationships], fn relationships ->
      Map.new(relationships, fn {name, spec} -> {name, engine_relationship(spec, mode)} end)
    end)
  end

  defp engine_relationship(%{} = spec, mode) do
    spec
    |> Map.drop([:bind_on_create, :max_items])
    |> update_present([:domain], &engine_domain(&1, mode))
  end

  defp engine_relationship(spec, _mode), do: spec

  defp engine_relation(relation, mode) do
    update_present(relation, [:associations], fn associations ->
      Map.new(associations, fn {name, association} ->
        {name, engine_association(association, mode)}
      end)
    end)
  end

  defp engine_association(%{@condition_mark => :one} = association, :write),
    do: Map.drop(association, [@condition_mark, @unlimited_mark, :where, :conditions])

  defp engine_association(%{} = association, _mode), do: unmarked(association)

  defp engine_association(association, _mode), do: association

  # Updates the map at `path` if there is one.
  defp update_present(%{} = map, [key], fun) do
    case map do
      %{^key => %{} = value} -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp update_present(%{} = map, [key | rest], fun),
    do: update_present(map, [key], &update_present(&1, rest, fun))

  defp update_present(other, _path, _fun), do: other

  @doc false
  # Whether a join over `association` would show rows that the related domain's
  # required filters exclude.
  def unlimited?(association), do: Map.has_key?(association, @unlimited_mark)

  @doc false
  def unmarked(association), do: Map.drop(association, [@condition_mark, @unlimited_mark])

  @doc false
  # The required filters of `domain` as an association `where`, or `:error` when
  # that form cannot express them.
  def required_policy(domain) do
    fields = domain |> lenient_get(:source) |> lenient_get(:fields) |> List.wrap()

    domain
    |> lenient_get(:required_filters)
    |> List.wrap()
    |> Enum.reduce_while({:ok, %{}}, fn filter, {:ok, policy} ->
      with {:ok, added} <- filter_policy(filter, fields),
           {:ok, policy} <- merge_policy(policy, added) do
        {:cont, {:ok, policy}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp filter_policy({:and, filters}, fields) when is_list(filters),
    do: required_policy(%{source: %{fields: fields}, required_filters: filters})

  defp filter_policy({field, {op, value}}, fields) when op in [:eq, "eq", :=, "="],
    do: filter_policy({field, value}, fields)

  defp filter_policy({field, value}, fields)
       when (is_atom(field) or is_binary(field)) and
              (is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value)) do
    case Enum.find(fields, &(to_string(&1) == to_string(field))) do
      nil -> :error
      declared -> {:ok, %{declared => value}}
    end
  end

  defp filter_policy(_filter, _fields), do: :error

  defp merge_policy(left, right) do
    left = Map.new(left, fn {field, value} -> {to_string(field), {field, value}} end)
    right = Map.new(right, fn {field, value} -> {to_string(field), {field, value}} end)

    if Enum.all?(right, fn {name, {_, value}} ->
         match?({_, ^value}, left[name] || {nil, value})
       end),
       do: {:ok, left |> Map.merge(right) |> Map.values() |> Map.new()},
       else: :error
  end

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
        {:ok, normalize_redactions(expanded, key)}
      end
    end
  end

  # A domain can list redacted fields beside its source. Those of its own relation
  # have to sit on it before that is read under another domain; those on a path to
  # a joined one are carried along (`carry_redactions/3`).
  defp normalize_redactions(domain, key) do
    case Redaction.normalize(domain) do
      {:ok, normalized} ->
        normalized

      {:error, errors} ->
        raise ArgumentError,
              "domain #{inspect(key)} redacts unknown fields: #{inspect(errors)}"
    end
  end

  # The paths a related domain withholds, as seen from the domain that reads it.
  defp carry_redactions(domain, rel, related) do
    case Redaction.below(related, []) do
      [] ->
        domain

      paths ->
        Map.update(
          domain,
          :redact_fields,
          Enum.map(paths, &"#{rel}.#{&1}"),
          &Enum.uniq(List.wrap(&1) ++ Enum.map(paths, fn path -> "#{rel}.#{path}" end))
        )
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
      check_opts!(:rim, parent_key, rel, opts, @rim_opts)
      target_name = Keyword.fetch!(opts, :domain)
      [{owner_key, related_key}] = Keyword.fetch!(opts, :keys)

      case expand(raw, target_name, visiting) do
        {:ok, target_domain} ->
          schema_entry = build_schema_entry(target_domain)

          assoc_entry =
            build_association!(acc, parent_key, rel, opts, target_domain, %{
              owner_key: owner_key,
              related_key: related_key,
              cardinality: :one
            })

          join_entry = build_join_entry(acc, rel, opts, target_domain)

          updated =
            acc
            |> put_named([:source, :associations], rel, assoc_entry)
            |> update_in([:schemas], fn existing ->
              (existing || %{})
              |> merge_schemas!(Map.get(target_domain, :schemas) || %{}, parent_key)
              |> merge_schemas!(%{rel => schema_entry}, parent_key)
            end)
            |> put_named([:joins], rel, join_entry)
            |> carry_redactions(rel, target_domain)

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
      check_opts!(:owned, parent_key, rel, opts, @owned_opts)
      target_name = Keyword.fetch!(opts, :domain)
      [{parent_key_col, child_key_col}] = Keyword.fetch!(opts, :keys)
      authored = named(acc, [:writes, :relationships], rel)
      cardinality = Keyword.get(opts, :cardinality, :many)

      case expand(raw, target_name, visiting) do
        {:ok, child_domain} ->
          write =
            Map.new(
              [
                modes:
                  Keyword.get(opts, :modes) || authored[:write][:modes] || [:delta, :append_only]
              ] ++
                Keyword.take(opts, [:min_items, :unique_by])
            )

          # Bounds are kept on the relationship so that every level of a cone finds
          # them.
          rel_spec =
            authored
            |> Map.merge(%{
              writable: true,
              cardinality: cardinality,
              ownership: :composition,
              domain: child_domain,
              parent_key: parent_key_col,
              child_key: child_key_col,
              identity_fields:
                Keyword.get(opts, :identity_fields) || authored[:identity_fields] ||
                  [child_domain.source.primary_key],
              allowed_ops:
                Keyword.get(opts, :ops) || authored[:allowed_ops] || [:insert, :update, :delete],
              write: Map.merge(authored[:write] || %{}, write)
            })
            |> Map.merge(Map.new(Keyword.take(opts, [:bind_on_create, :max_items])))

          assoc_entry =
            build_association!(acc, parent_key, rel, opts, child_domain, %{
              owner_key: parent_key_col,
              related_key: child_key_col,
              cardinality: cardinality
            })

          schema_entry = build_schema_entry(child_domain)
          join_entry = build_join_entry(acc, rel, opts, child_domain)

          updated =
            acc
            |> put_named([:source, :associations], rel, assoc_entry)
            |> update_in([:schemas], fn existing ->
              (existing || %{})
              |> merge_schemas!(Map.get(child_domain, :schemas) || %{}, parent_key)
              |> merge_schemas!(%{rel => schema_entry}, parent_key)
            end)
            |> put_named([:joins], rel, join_entry)
            |> put_named([:writes, :relationships], rel, rel_spec)
            |> carry_redactions(rel, child_domain)

          {:cont, {:ok, updated}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp check_opts!(macro, parent_key, rel, opts, known) do
    case Keyword.keys(opts) -- known do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown options #{inspect(unknown)} for #{macro} #{inspect(rel)} of domain " <>
                "#{inspect(parent_key)}; it takes #{inspect(known)}"
    end
  end

  # The entry called `name`, as an atom or a string, in the map at `path`.
  defp named(domain, path, name) do
    entries = Enum.reduce(path, domain, &Map.get(&2 || %{}, &1)) || %{}
    Map.get(entries, name) || Map.get(entries, to_string(name)) || %{}
  end

  defp put_named(map, [], name, entry),
    do: (map || %{}) |> Map.delete(to_string(name)) |> Map.put(name, entry)

  defp put_named(map, [key | rest], name, entry) do
    map = map || %{}
    Map.put(map, key, put_named(Map.get(map, key), rest, name, entry))
  end

  # A domain may declare the association itself; what it says there still holds.
  defp build_association!(domain, parent_key, rel, opts, target_domain, keys) do
    authored = named(domain, [:source, :associations], rel)

    disputed =
      Enum.filter(keys, fn {key, value} ->
        to_string(authored[key] || value) != to_string(value)
      end)

    if disputed != [] or Map.has_key?(authored, :through) or Map.has_key?(authored, :join_through) do
      raise ArgumentError,
            "relationship #{inspect(rel)} of domain #{inspect(parent_key)} is declared by the " <>
              "domain with other keys or cardinality than by the registry"
    end

    entry =
      authored
      |> Map.merge(keys)
      |> Map.merge(%{queryable: rel, field: rel})
      |> Map.merge(Map.new(Keyword.take(opts, @association_opts -- [:where])))

    wheres = [authored[:where], Keyword.get(opts, :where)]

    where =
      Enum.reduce(wheres, %{}, fn where, acc ->
        case merge_policy(acc, where || %{}) do
          {:ok, merged} -> merged
          :error -> raise ArgumentError, conflicting_where(rel, parent_key)
        end
      end)

    case required_policy(target_domain) do
      {:ok, policy} ->
        case merge_policy(where, policy) do
          {:ok, where} -> entry |> put_where(where) |> mark_condition(target_domain)
          :error -> raise ArgumentError, conflicting_where(rel, parent_key)
        end

      :error ->
        entry
        |> put_where(where)
        |> mark_condition(target_domain)
        |> Map.put(@unlimited_mark, true)
    end
  end

  defp conflicting_where(rel, parent_key) do
    "relationship #{inspect(rel)} of domain #{inspect(parent_key)} can match no row: its " <>
      "conditions name different values for one field"
  end

  defp put_where(entry, where) when where == %{}, do: Map.delete(entry, :where)
  defp put_where(entry, where), do: Map.put(entry, :where, where)

  # Only a rim by primary key says which row a foreign key names.
  defp mark_condition(entry, target_domain) do
    conditional? = Map.has_key?(entry, :where) or Map.has_key?(entry, :conditions)
    by_key? = to_string(entry.related_key) == to_string(target_domain.source.primary_key)

    if conditional? and by_key?,
      do: Map.put(entry, @condition_mark, entry.cardinality),
      else: entry
  end

  # Everything the source says about its table holds under another domain as well.
  defp build_schema_entry(%{source: source} = domain) do
    entry =
      Map.merge(
        %{
          name: Map.get(domain, :name, to_string(source.source_table)),
          redact_fields: [],
          associations: %{}
        },
        source
      )

    case tenant_field(domain) do
      nil -> entry
      field -> Map.put(entry, :tenant_field, field)
    end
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

  defp build_join_entry(domain, rel, opts, target_domain) do
    authored = named(domain, [:joins], rel)
    nested = Map.merge(authored[:joins] || %{}, Map.get(target_domain, :joins) || %{})

    entry =
      Map.merge(authored, %{
        type: Keyword.get(opts, :join_type) || authored[:type] || :left,
        name: authored[:name] || Map.get(target_domain, :name, to_string(rel))
      })

    if nested == %{}, do: entry, else: Map.put(entry, :joins, nested)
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
