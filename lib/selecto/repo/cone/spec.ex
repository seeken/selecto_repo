defmodule Selecto.Repo.Cone.Spec do
  @moduledoc """
  Parses a `Selecto.Repo.Query` against a Selecto domain into a recursive
  apex / rim / owned-child tree, enforcing static cone-editability rules.
  """

  alias Selecto.Repo.{Error, Query}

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
          link_fields: [String.t()]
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
    # Fields loaded only to group children under their row, and stripped afterwards.
    link_fields: []
  ]

  @doc """
  Build a `%Spec{}` for `query` and `domain`.

  `mode` is `:rows` (read-only shaped projection — allows aggregates, group_by,
  distinct, and to-many filters) or `:cone` (editable cone — fails closed on
  aggregates, group_by, distinct, and direct to-many filters).
  """
  @spec build(map(), Query.t(), :rows | :cone) :: {:ok, t()} | {:error, Selecto.Error.t()}
  def build(domain, %Query{} = query, mode) when mode in [:rows, :cone] do
    with :ok <- validate_query_shape(domain, query, mode) do
      selected =
        case query.selected do
          [] -> default_fields(domain)
          list -> list
        end

      build_for_domain(domain, selected, mode)
    end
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

  defp filter_mentions_to_many?({field, _val}, to_many) when is_binary(field) or is_atom(field),
    do: dotted_head_in?(field, to_many)

  defp filter_mentions_to_many?({field, _op, _val}, to_many)
       when is_binary(field) or is_atom(field),
       do: dotted_head_in?(field, to_many)

  defp filter_mentions_to_many?(_, _), do: false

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

  defp build_for_domain(domain, selected, mode) do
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
           Enum.reduce_while(selected, {:ok, init}, fn item, {:ok, acc} ->
             classify_select_item(item, acc, known_fields, assocs, schemas, write_rels, mode)
           end),
         {:ok, rims} <- build_rims(grouped.rim_paths, assocs, schemas),
         {:ok, children} <- build_children(grouped.child_paths, domain, assocs, write_rels, mode) do
      selected_root_set = MapSet.new(grouped.root_fields)

      root_fields =
        if MapSet.member?(selected_root_set, pk),
          do: Enum.uniq(grouped.root_fields),
          else: [pk | Enum.uniq(grouped.root_fields)]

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
         root_fields: root_fields ++ link_fields,
         link_fields: link_fields,
         selected_root_fields: selected_root_set,
         raw_selects: grouped.raw_selects,
         rims: rims,
         children: children,
         updatable_relationships: updatable
       }}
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

      case build_rim_node(rel_name, assoc, schema, sub_paths, schemas) do
        {:ok, rim_spec} -> {:cont, {:ok, Map.put(acc, rel_name, rim_spec)}}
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
        with {:ok, nested_rims} <- build_rims(nested_paths, sub_assocs, root_schemas) do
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
          case build_for_domain(child_domain, sub_paths, mode) do
            {:ok, child_spec} ->
              parent_key_str = to_string(parent_key)
              child_key_str = to_string(child_key)

              # Ensure child_key is fetched so loader can group children by parent
              child_fields =
                if child_key_str in child_spec.root_fields,
                  do: child_spec.root_fields,
                  else: [child_key_str | child_spec.root_fields]

              # The loader strips child_key itself, once it has grouped by it.
              child_spec = %{
                child_spec
                | root_fields: child_fields,
                  link_fields: List.delete(child_spec.link_fields, child_key_str)
              }

              entry = %{
                name: rel_name,
                rel_spec: write_rel || %{},
                writable?: writable?,
                parent_key: parent_key_str,
                child_key: child_key_str,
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
            joins: Map.get(parent_domain, :joins, %{})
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

  defp default_fields(domain) do
    domain.source.fields |> Enum.map(&to_string/1)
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
