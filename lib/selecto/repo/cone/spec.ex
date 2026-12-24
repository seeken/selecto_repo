defmodule Selecto.Repo.Cone.Spec do
  @moduledoc """
  Parses a `Selecto.Repo.Query` against a Selecto domain into a recursive
  apex / rim / owned-child tree, enforcing static cone-editability rules.
  """

  alias Selecto.Domain.Redaction
  alias Selecto.Repo.{Error, Query, Registry}

  @type rim_spec :: %{
          name: String.t(),
          assoc: map(),
          schema: map(),
          fields: [String.t()],
          nested_rims: %{String.t() => rim_spec()}
        }

  @type child_spec :: %{
          name: String.t(),
          rel_spec: map(),
          writable?: boolean(),
          link: :key | {:association, map()},
          parent_key: String.t(),
          child_key: String.t(),
          domain: map(),
          spec: t()
        }

  @type t :: %__MODULE__{
          domain: map(),
          primary_key: String.t(),
          root_fields: [String.t()],
          selected_root_fields: MapSet.t(String.t()),
          raw_selects: [term()],
          rims: %{String.t() => rim_spec()},
          children: %{String.t() => child_spec()},
          updatable_relationships: [String.t()],
          link_fields: [String.t()],
          summary?: boolean(),
          group_by: [String.t()]
        }

  defstruct [
    :domain,
    :primary_key,
    root_fields: [],
    selected_root_fields: MapSet.new(),
    raw_selects: [],
    rims: %{},
    children: %{},
    updatable_relationships: [],
    # Fields loaded only to group children under their row. They are no output.
    link_fields: [],
    # A summary has no row identity, so nothing is added to what was selected.
    summary?: false,
    group_by: []
  ]

  @doc """
  Build a `%Spec{}` for `query` and `domain`.

  `mode` is `:rows` (read-only shaped projection — allows aggregates, group_by,
  distinct over plain fields, and to-many filters) or `:cone` (editable cone — fails closed on
  aggregates, group_by, distinct, and direct to-many filters).
  """
  @spec build(map(), Query.t(), :rows | :cone) :: {:ok, t()} | {:error, Selecto.Error.t()}
  def build(domain, %Query{} = query, mode) when mode in [:rows, :cone] do
    selected = if query.selected == [], do: default_fields(domain), else: query.selected
    summary? = query.group_by != [] or query.distinct or Enum.any?(selected, &aggregate?/1)

    with :ok <- validate_query_shape(domain, query, mode),
         :ok <- validate_limited_joins(domain, query),
         {:ok, spec} <- build_for_domain(domain, selected, mode, summary?) do
      resolve_grouping(spec, query)
    end
  end

  @aggregates ~w(count count_distinct sum avg min max stddev variance string_agg array_agg
                 array_agg_distinct json_agg jsonb_agg bool_and bool_or every ratio_of_sums)

  defp aggregate?({:window, _call, _opts}), do: false
  defp aggregate?({:func, name, args}), do: aggregate_name?(name) or aggregate?(args)
  defp aggregate?({:func, name, args, _opts}), do: aggregate_name?(name) or aggregate?(args)

  defp aggregate?(expr) when is_tuple(expr) and tuple_size(expr) > 1 do
    [op | args] = Tuple.to_list(expr)
    aggregate_name?(op) or Enum.any?(args, &aggregate?/1)
  end

  defp aggregate?(exprs) when is_list(exprs), do: Enum.any?(exprs, &aggregate?/1)
  defp aggregate?(_expr), do: false

  defp aggregate_name?(name) when is_atom(name) or is_binary(name),
    do: name |> to_string() |> String.downcase() |> then(&(&1 in @aggregates))

  defp aggregate_name?(_name), do: false

  # Which fields the statement groups by, for a summary.
  defp resolve_grouping(%__MODULE__{summary?: false} = spec, _query), do: {:ok, spec}

  defp resolve_grouping(spec, %Query{distinct: false} = query) do
    with :ok <- validate_child_links(spec, query.group_by, "group_by"),
         do: {:ok, %{spec | group_by: query.group_by}}
  end

  # A grouped row is unlike every other if all grouped fields are selected, and an
  # aggregate without a group gives one row.
  defp resolve_grouping(spec, %Query{group_by: [_ | _]} = query) do
    case query.group_by -- output_fields(spec) do
      [] ->
        resolve_grouping(spec, %{query | distinct: false})

      missing ->
        distinct_error(
          "distinct over grouped rows needs every grouped field selected; missing " <>
            Enum.join(missing, ", "),
          %{fields: missing}
        )
    end
  end

  # Selecting distinct plain fields is grouping by them.
  defp resolve_grouping(spec, query) do
    fields = output_fields(spec)
    unselected = for order <- query.orders, name = order_name(order), name not in fields, do: name

    cond do
      Enum.any?(spec.raw_selects, &aggregate?/1) ->
        resolve_grouping(spec, %{query | distinct: false})

      spec.raw_selects != [] ->
        distinct_error(
          "distinct applies to plain fields only, not to #{inspect(hd(spec.raw_selects))}; " <>
            "use group_by instead",
          %{selection: inspect(hd(spec.raw_selects))}
        )

      unselected != [] ->
        distinct_error(
          "distinct rows can be ordered by selected fields only, not by " <>
            Enum.join(unselected, ", "),
          %{fields: unselected}
        )

      true ->
        linked = if spec.primary_key in fields, do: fields ++ spec.link_fields, else: fields

        with :ok <- validate_child_links(spec, linked, "select"),
             do: {:ok, %{spec | group_by: linked}}
    end
  end

  defp order_name({field, _dir}) when is_binary(field), do: field
  defp order_name(other), do: inspect(other)

  defp distinct_error(message, details),
    do: Error.error(:repo_invalid_argument, message, Map.put(details, :reason, :distinct))

  defp validate_child_links(spec, fields, clause) do
    case Enum.find(spec.children, fn {_name, child} -> child.parent_key not in fields end) do
      nil ->
        :ok

      {name, child} ->
        Error.error(
          :repo_invalid_argument,
          "child collection '#{name}' of a summary needs '#{child.parent_key}' in #{clause}",
          %{relationship: name, field: child.parent_key, reason: :child_key_not_grouped}
        )
    end
  end

  # The root and rim fields of `spec`, by their paths.
  defp output_fields(spec) do
    spec.root_fields ++ Enum.flat_map(spec.rims, fn {name, rim} -> rim_fields(rim, name) end)
  end

  defp rim_fields(rim, path) do
    Enum.map(rim.fields, &"#{path}.#{&1}") ++
      Enum.flat_map(rim.nested_rims, fn {name, rim} -> rim_fields(rim, "#{path}.#{name}") end)
  end

  # A join reads the related table without its domain. Where the registry could not
  # put that domain's required filters on the association, the join is refused.
  defp validate_limited_joins(domain, query) do
    schemas = Map.get(domain, :schemas) || %{}
    terms = [query.filters |> List.wrap(), query.orders, query.group_by, expressions(query)]

    terms
    |> references()
    |> Enum.find_value(:ok, fn reference ->
      steps = reference |> String.split(".") |> Enum.drop(-1)
      name = unlimited_step(domain.source, steps, schemas)
      name && unlimited_error(name)
    end)
  end

  defp expressions(query), do: Enum.reject(query.selected, &(is_atom(&1) or is_binary(&1)))

  defp references(term) when is_binary(term), do: [term]
  defp references(term) when is_list(term), do: Enum.flat_map(term, &references/1)

  # The value beside a field is no reference.
  defp references({field, value}) when is_binary(field) and (is_binary(value) or is_list(value)),
    do: [field]

  defp references(term) when is_tuple(term), do: term |> Tuple.to_list() |> references()
  defp references(term) when is_atom(term), do: [Atom.to_string(term)]
  defp references(_term), do: []

  defp unlimited_step(_relation, [], _schemas), do: nil

  defp unlimited_step(relation, [name | rest], schemas) do
    case find_by_string_key(Map.get(relation, :associations) || %{}, name) do
      nil ->
        nil

      association ->
        if Registry.unlimited?(association) do
          name
        else
          target = find_by_string_key(schemas, to_string(Map.get(association, :queryable)))
          unlimited_step(target || %{}, rest, schemas)
        end
    end
  end

  defp unlimited_error(name) do
    Error.error(
      :repo_invalid_argument,
      "relationship '#{name}' cannot be joined: its domain has a required filter that is no " <>
        "equality on a field of its own",
      %{relationship: name, reason: :required_filter_not_applied}
    )
  end

  defp validate_query_shape(_domain, _query, :rows), do: :ok

  defp validate_query_shape(domain, %Query{} = query, :cone) do
    cond do
      query.group_by != [] ->
        Error.error(
          :repo_query_not_updatable,
          "cones cannot be loaded from GROUP BY queries; use rows() for read-only projections",
          %{reason: :group_by}
        )

      query.distinct ->
        Error.error(
          :repo_query_not_updatable,
          "cones cannot be loaded from DISTINCT queries; use rows() for read-only projections",
          %{reason: :distinct}
        )

      has_to_many_filter?(domain, query.filters) ->
        Error.error(
          :repo_query_not_updatable,
          "direct to-many WHERE filters are not allowed on editable cones; use rows() or an EXISTS predicate",
          %{reason: :to_many_filter}
        )

      true ->
        :ok
    end
  end

  defp has_to_many_filter?(domain, filters) do
    to_many = to_many_names(domain)

    Enum.any?(filters, fn filter ->
      filter_mentions_to_many?(filter, to_many)
    end)
  end

  defp filter_mentions_to_many?({op, list}, to_many)
       when op in [:and, :or, :not] and is_list(list),
       do: Enum.any?(list, &filter_mentions_to_many?(&1, to_many))

  defp filter_mentions_to_many?({:not, inner}, to_many),
    do: filter_mentions_to_many?(inner, to_many)

  # An EXISTS repeats no row.
  defp filter_mentions_to_many?(filter, _to_many)
       when elem(filter, 0) in [:exists, :related_exists],
       do: false

  defp filter_mentions_to_many?({:udf, _id, args}, to_many), do: reads_to_many?(args, to_many)

  defp filter_mentions_to_many?({op, field, _value}, to_many)
       when op in [:array_contains, :array_contained, :array_overlap, :array_eq] or
              op == :json_path_exists,
       do: reads_to_many?(field, to_many)

  defp filter_mentions_to_many?(filter, to_many) when is_tuple(filter),
    do: filter |> elem(0) |> reads_to_many?(to_many)

  defp filter_mentions_to_many?(_filter, _to_many), do: false

  defp reads_to_many?(term, to_many),
    do: term |> references() |> Enum.any?(&dotted_head_in?(&1, to_many))

  defp dotted_head_in?(field, to_many) do
    case String.split(to_string(field), ".", parts: 2) do
      [head, _rest] -> MapSet.member?(to_many, head)
      _ -> false
    end
  end

  defp to_many_names(domain) do
    assocs = get_in(domain, [:source, :associations]) || %{}
    write_rels = get_in(domain, [:writes, :relationships]) || %{}

    from_assocs =
      for {k, v} <- assocs, Map.get(v, :cardinality) == :many, do: to_string(k)

    from_writes =
      for {k, v} <- write_rels, Map.get(v, :cardinality, :many) == :many, do: to_string(k)

    MapSet.new(from_assocs ++ from_writes)
  end

  defp build_for_domain(domain, selected, mode, summary? \\ false) do
    source = domain.source
    pk = to_string(source.primary_key)
    known_fields = source.fields |> Enum.map(&to_string/1) |> MapSet.new()
    assocs = Map.get(source, :associations, %{})
    schemas = Map.get(domain, :schemas, %{})
    write_rels = get_in(domain, [:writes, :relationships]) || %{}

    init = %{
      root_fields: [],
      raw_selects: [],
      rim_paths: %{},
      child_paths: %{}
    }

    with {:ok, grouped} <-
           selected
           |> Enum.map(&json_path(&1, source, [assocs, write_rels]))
           |> Enum.reduce_while({:ok, init}, fn item, {:ok, acc} ->
             classify_select_item(item, acc, known_fields, assocs, schemas, write_rels, mode)
           end),
         {:ok, rims} <- build_rims(grouped.rim_paths, assocs, schemas),
         {:ok, children} <- build_children(grouped.child_paths, domain, assocs, write_rels, mode),
         selected_root_set = MapSet.new(grouped.root_fields),
         root_fields = Enum.uniq(grouped.root_fields),
         root_fields =
           if(summary? or pk in root_fields, do: root_fields, else: [pk | root_fields]),
         raw_selects = Enum.uniq(grouped.raw_selects),
         :ok <-
           validate_output_names(
             root_fields ++
               Enum.map(named_expressions(raw_selects), &elem(&1, 1)) ++
               Map.keys(rims) ++ Map.keys(children)
           ) do
      link_fields =
        children
        |> Enum.map(fn {_name, child} -> child.parent_key end)
        |> Enum.uniq()
        |> Enum.reject(&(&1 in root_fields))

      updatable =
        children
        |> Enum.filter(fn {_k, c} -> c.writable? end)
        |> Enum.map(fn {k, _c} -> k end)
        |> Enum.sort()

      {:ok,
       %__MODULE__{
         domain: domain,
         primary_key: pk,
         root_fields: root_fields,
         link_fields: link_fields,
         summary?: summary?,
         selected_root_fields: selected_root_set,
         raw_selects: raw_selects,
         rims: rims,
         children: children,
         updatable_relationships: updatable
       }}
    end
  end

  # A path into a JSON column is an expression with the path as its name. The name of a
  # relationship in front of a path is always the relationship's.
  defp json_path(item, source, relationships) when is_atom(item) or is_binary(item) do
    path = to_string(item)

    with [column, _rest] <- String.split(path, ".", parts: 2),
         true <- Selecto.Json.json_column?(source, column),
         false <- Enum.any?(relationships, &find_by_string_key(&1, column)) do
      {:field, path, path}
    else
      _ -> item
    end
  end

  defp json_path(item, _source, _relationships), do: item

  @doc false
  # Each selected expression with the name of its output.
  def named_expressions(expressions) do
    expressions
    |> Enum.with_index()
    |> Enum.map(fn {expr, idx} -> {expr, output_name(expr, idx)} end)
  end

  defp output_name({op, _expr, name}, _idx) when op in [:as, :field], do: to_string(name)

  defp output_name({:func, _name, _args, opts}, idx) when is_list(opts),
    do: to_string(Keyword.get(opts, :as) || "expr_#{idx}")

  defp output_name({op, field}, _idx)
       when is_atom(op) and (is_binary(field) or is_atom(field)),
       do: "#{op}_#{field}"

  defp output_name(_expr, idx), do: "expr_#{idx}"

  defp validate_output_names(names) do
    case Enum.uniq(names -- Enum.uniq(names)) do
      [] ->
        :ok

      [name | _] ->
        Error.error(
          :repo_invalid_argument,
          "more than one output is named '#{name}'; give each selection its own name",
          %{output: name, reason: :duplicate_output}
        )
    end
  end

  defp classify_select_item(item, acc, known_fields, assocs, schemas, write_rels, mode)
       when is_atom(item) or is_binary(item) do
    path = to_string(item)

    case String.split(path, ".", parts: 2) do
      [field] ->
        if MapSet.member?(known_fields, field) do
          {:cont, {:ok, %{acc | root_fields: acc.root_fields ++ [field]}}}
        else
          {:halt, Error.error(:repo_unknown_field, "unknown field '#{field}'", %{field: field})}
        end

      [rel_name, rest] ->
        classify_dotted(rel_name, rest, acc, assocs, schemas, write_rels, mode)
    end
  end

  defp classify_select_item(expr, acc, _known_fields, _assocs, _schemas, _write_rels, :rows) do
    {:cont, {:ok, %{acc | raw_selects: acc.raw_selects ++ [expr]}}}
  end

  defp classify_select_item(expr, _acc, _known_fields, _assocs, _schemas, _write_rels, :cone) do
    {:halt,
     Error.error(
       :repo_query_not_updatable,
       "computed or aggregate selections are not allowed on editable cones; use rows() instead",
       %{reason: :non_column_selection, selection: inspect(expr)}
     )}
  end

  defp classify_dotted(rel_name, rest, acc, assocs, schemas, write_rels, _mode) do
    assoc = find_by_string_key(assocs, rel_name)
    write_rel = find_by_string_key(write_rels, rel_name)

    cond do
      is_map(write_rel) and Map.get(write_rel, :cardinality, :many) == :many ->
        child_paths = Map.update(acc.child_paths, rel_name, [rest], &(&1 ++ [rest]))
        {:cont, {:ok, %{acc | child_paths: child_paths}}}

      is_map(assoc) and Map.get(assoc, :cardinality) == :many ->
        child_paths = Map.update(acc.child_paths, rel_name, [rest], &(&1 ++ [rest]))
        {:cont, {:ok, %{acc | child_paths: child_paths}}}

      is_map(assoc) ->
        queryable = Map.get(assoc, :queryable)
        schema = find_by_string_key(schemas, to_string(queryable))

        if is_map(schema) do
          rim_paths = Map.update(acc.rim_paths, rel_name, [rest], &(&1 ++ [rest]))
          {:cont, {:ok, %{acc | rim_paths: rim_paths}}}
        else
          {:halt,
           Error.error(
             :repo_unknown_relationship,
             "unknown schema for relationship '#{rel_name}'",
             %{relationship: rel_name}
           )}
        end

      true ->
        {:halt,
         Error.error(
           :repo_unknown_relationship,
           "unknown relationship '#{rel_name}'",
           %{relationship: rel_name}
         )}
    end
  end

  defp build_rims(rim_paths, assocs, schemas) do
    Enum.reduce_while(rim_paths, {:ok, %{}}, fn {rel_name, sub_paths}, {:ok, acc} ->
      assoc = find_by_string_key(assocs, rel_name)
      schema = find_by_string_key(schemas, to_string(Map.get(assoc, :queryable)))

      with false <- Registry.unlimited?(assoc),
           {:ok, rim_spec} <- build_rim_node(rel_name, assoc, schema, sub_paths, schemas) do
        {:cont, {:ok, Map.put(acc, rel_name, rim_spec)}}
      else
        true -> {:halt, unlimited_error(rel_name)}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp build_rim_node(rel_name, assoc, schema, sub_paths, root_schemas) do
    known = Map.get(schema, :fields, []) |> Enum.map(&to_string/1) |> MapSet.new()
    sub_assocs = Map.get(schema, :associations, %{})

    Enum.reduce_while(sub_paths, {:ok, {[], %{}}}, fn path, {:ok, {fields, nested}} ->
      case String.split(path, ".", parts: 2) do
        [field] ->
          if MapSet.member?(known, field) do
            {:cont, {:ok, {fields ++ [field], nested}}}
          else
            {:halt,
             Error.error(:repo_unknown_field, "unknown field '#{field}' on rim '#{rel_name}'", %{
               relationship: rel_name,
               field: field
             })}
          end

        [sub_rel, rest] ->
          case find_by_string_key(sub_assocs, sub_rel) do
            nil ->
              {:halt,
               Error.error(
                 :repo_unknown_relationship,
                 "unknown nested rim '#{sub_rel}' on '#{rel_name}'",
                 %{relationship: sub_rel, parent: rel_name}
               )}

            _sub_assoc ->
              {:cont, {:ok, {fields, Map.update(nested, sub_rel, [rest], &(&1 ++ [rest]))}}}
          end
      end
    end)
    |> case do
      {:error, _} = err ->
        err

      {:ok, {fields, nested_paths}} ->
        with {:ok, nested_rims} <- build_rims(nested_paths, sub_assocs, root_schemas),
             :ok <- validate_output_names(Enum.uniq(fields) ++ Map.keys(nested_rims)) do
          {:ok,
           %{
             name: rel_name,
             assoc: assoc,
             schema: schema,
             fields: Enum.uniq(fields),
             nested_rims: nested_rims
           }}
        end
    end
  end

  defp build_children(child_paths, parent_domain, assocs, write_rels, mode) do
    Enum.reduce_while(child_paths, {:ok, %{}}, fn {rel_name, sub_paths}, {:ok, acc} ->
      write_rel = find_by_string_key(write_rels, rel_name)
      assoc = find_by_string_key(assocs, rel_name)

      case resolve_child_domain(rel_name, write_rel, assoc, parent_domain) do
        {:ok, child_domain, parent_key, child_key, writable?} ->
          read_domain = withhold(child_domain, Redaction.below(parent_domain, [rel_name]))

          with :ok <- validate_readable_keys(read_domain, child_key, rel_name),
               {:ok, spec} <- build_for_domain(read_domain, sub_paths, mode) do
            {:ok, spec}
          end
          |> case do
            {:ok, child_spec} ->
              link = child_link(assoc, write_rel)

              # Children found by their keys carry the parent's key. Children found
              # through the association are matched by both primary keys.
              {parent_key, child_key} =
                case link do
                  :key -> {to_string(parent_key), to_string(child_key)}
                  _association -> {to_string(parent_domain.source.primary_key), nil}
                end

              child_spec =
                if link == :key and child_key not in child_spec.root_fields,
                  do: %{child_spec | link_fields: Enum.uniq([child_key | child_spec.link_fields])},
                  else: child_spec

              entry = %{
                name: rel_name,
                rel_spec: write_rel || %{},
                writable?: writable?,
                link: link,
                parent_key: parent_key,
                child_key: child_key,
                domain: child_domain,
                spec: child_spec
              }

              {:cont, {:ok, Map.put(acc, rel_name, entry)}}

            {:error, _} = err ->
              {:halt, err}
          end

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  # What the parent withholds below its path to the children.
  defp withhold(child_domain, []), do: child_domain

  defp withhold(child_domain, names),
    do: Map.update(child_domain, :redact_fields, names, &Redaction.union(&1, names))

  # A row of a collection is found by these keys, and shows its own.
  defp validate_readable_keys(domain, child_key, rel_name) do
    withheld = Redaction.root_fields(domain)

    case Enum.find([domain.source.primary_key, child_key], &(to_string(&1) in withheld)) do
      nil ->
        :ok

      key ->
        Error.error(
          :repo_invalid_argument,
          "child collection '#{rel_name}' needs its key '#{key}', which the domain withholds",
          %{relationship: rel_name, field: to_string(key), reason: :withheld_key}
        )
    end
  end

  @key_properties [:queryable, :field, :owner_key, :related_key, :cardinality, :name, :write]
  @key_properties @key_properties ++ Enum.map(@key_properties, &Atom.to_string/1)
  @conditions [:where, :conditions, "where", "conditions"]

  # An association that says more than which keys match (a condition, a scope key, a
  # table in between) has to pick the children itself.
  defp child_link(assoc, write_rel) when is_map(assoc) do
    # The child's own domain applies its required filters to every read.
    own_policy = Registry.required_policy(Map.get(write_rel || %{}, :domain))
    own_policy? = own_policy == {:ok, Map.get(assoc, :where)}

    assoc = Registry.unmarked(assoc)
    properties = Map.drop(assoc, @key_properties)
    properties = if own_policy?, do: Map.delete(properties, :where), else: properties

    if properties == %{}, do: :key, else: {:association, assoc}
  end

  defp child_link(_assoc, _write_rel), do: :key

  @doc false
  # Whether the association adds nothing to the keys but a `where` and `conditions`.
  def conditions_only?(%{link: {:association, association}}),
    do: Map.drop(association, @key_properties ++ @conditions) == %{}

  def conditions_only?(_child), do: false

  defp resolve_child_domain(rel_name, write_rel, assoc, parent_domain) do
    cond do
      is_map(write_rel) and is_map(Map.get(write_rel, :domain)) ->
        parent_key = Map.get(write_rel, :parent_key) || parent_domain.source.primary_key
        child_key = Map.get(write_rel, :child_key) || Map.get(assoc || %{}, :related_key)
        writable? = Map.get(write_rel, :writable) == true
        {:ok, write_rel.domain, parent_key, child_key, writable?}

      is_map(assoc) ->
        schemas = Map.get(parent_domain, :schemas, %{})
        schema = find_by_string_key(schemas, to_string(Map.get(assoc, :queryable)))

        if is_map(schema) do
          synthetic_domain = %{
            name: Map.get(schema, :name, rel_name),
            source: schema,
            schemas: schemas,
            joins: child_joins(parent_domain, rel_name, schema)
          }

          {:ok, synthetic_domain, Map.get(assoc, :owner_key), Map.get(assoc, :related_key), false}
        else
          Error.error(
            :repo_unknown_relationship,
            "cannot resolve child domain for '#{rel_name}'",
            %{relationship: rel_name}
          )
        end

      true ->
        Error.error(
          :repo_unknown_relationship,
          "unknown child relationship '#{rel_name}'",
          %{relationship: rel_name}
        )
    end
  end

  # A child is the root of its own query, so its joins are those below its own.
  defp child_joins(parent_domain, rel_name, schema) do
    joins = Map.get(parent_domain, :joins) || %{}
    associations = Map.get(schema, :associations) || %{}

    case find_by_string_key(joins, rel_name) do
      %{joins: %{} = nested} ->
        nested

      _ ->
        Map.filter(joins, fn {name, _join} ->
          is_map(find_by_string_key(associations, to_string(name)))
        end)
    end
  end

  # Selecto refuses a selection of redacted fields.
  defp default_fields(domain) do
    withheld = Redaction.root_fields(domain)
    domain.source.fields |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in withheld))
  end

  @doc false
  def find_by_string_key(map, target) when is_map(map) and is_binary(target) do
    case Map.fetch(map, target) do
      {:ok, val} ->
        val

      :error ->
        Enum.find_value(map, fn {k, v} ->
          if to_string(k) == target, do: v
        end)
    end
  end

  def find_by_string_key(_, _), do: nil
end
