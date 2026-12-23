defmodule Selecto.Repo.Cone.Loader do
  @moduledoc """
  Constant-queries-per-level loader for both read-only shaped rows (`load_rows/1`)
  and editable cones (`load_cones/1`).

  Level 0 queries the root table plus all selected to-one rims in a single SQL
  statement (capturing `row_revisions` atomically when declared). Each selected
  to-many child relationship loads in a single batched `IN` query per depth
  level — zero N+1 queries. A relationship whose association says more than which
  keys match, such as a fixed `where`, takes one query more per level: the
  association itself picks the children of each parent.

  Columns that only link rows are kept under `{:link, field}` and are never output.
  """

  alias Selecto.Repo.{Cone, Query, Session}
  alias Selecto.Repo.Cone.Spec

  @type row :: %{(String.t() | {:link, String.t()}) => term()}

  @spec load_rows(Query.t()) :: {:ok, [map()]} | {:error, Selecto.Error.t()}
  def load_rows(%Query{} = query) do
    with {:ok, domain} <- Session.fetch_domain(query.session, query.domain_key),
         {:ok, spec} <- Spec.build(domain, query, :rows),
         {:ok, {items, _revs, _child_revs}} <-
           fetch_level(query.session, domain, spec, query, :rows) do
      {:ok, Enum.map(items, &output/1)}
    end
  end

  @spec load_cones(Query.t()) :: {:ok, [Cone.t()]} | {:error, Selecto.Error.t()}
  def load_cones(%Query{} = query) do
    with {:ok, domain} <- Session.fetch_domain(query.session, query.domain_key),
         {:ok, spec} <- Spec.build(domain, query, :cone),
         {:ok, {items, revs, child_revs_list}} <-
           fetch_level(query.session, domain, spec, query, :cone) do
      cones =
        items
        |> Enum.map(&output/1)
        |> Enum.with_index()
        |> Enum.map(fn {item, idx} ->
          id = Map.get(item, spec.primary_key)
          rev = Enum.at(revs, idx)
          child_revs = Enum.at(child_revs_list, idx, %{})

          %Cone{
            domain_key: query.domain_key,
            domain: domain,
            spec: spec,
            id: id,
            value: item,
            baseline: item,
            row_revision: rev,
            child_revisions: child_revs,
            updatable_relationships: spec.updatable_relationships,
            query_filters: query.filters
          }
        end)

      {:ok, cones}
    end
  end

  defp fetch_level(session, domain, %Spec{} = spec, %Query{} = query, mode) do
    with {:ok, engine} <- Session.engine(session, domain) do
      {select_exprs, col_plan} = build_select_plan(spec)

      selecto =
        engine
        |> Selecto.select(select_exprs)
        |> apply_filters(query.filters)
        |> apply_group_by(spec.group_by)
        |> apply_orders(query.orders)
        |> apply_limit(query.limit)
        |> apply_offset(query.offset)

      exec_result =
        if mode == :cone and has_row_revision?(domain) do
          Selecto.execute_with_metadata(selecto)
        else
          case Selecto.execute(selecto) do
            {:ok, data} -> {:ok, data, %{}}
            {:error, _} = err -> err
          end
        end

      with {:ok, {raw_rows, _columns, _aliases}, metadata} <- exec_result do
        revs = Map.get(metadata, :row_revisions, [])
        parents = Enum.map(raw_rows, &hydrate_row(&1, col_plan, spec))
        load_children_recursive(session, parents, revs, spec, mode)
      end
    end
  end

  defp load_children_recursive(session, parents, revs, %Spec{} = spec, mode) do
    init_child_revs = List.duplicate(%{}, length(parents))

    spec.children
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.reduce_while({:ok, {parents, init_child_revs}}, fn {rel_name, child_cfg},
                                                               {:ok, {acc_parents, acc_crevs}} ->
      parent_ids =
        acc_parents
        |> Enum.map(&column(&1, spec, child_cfg.parent_key))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      case fetch_children_batch(session, spec, child_cfg, parent_ids, mode) do
        {:ok, children_by_parent} ->
          {next_parents, next_crevs} =
            acc_parents
            |> Enum.zip(acc_crevs)
            |> Enum.map(fn {parent, crevs} ->
              children =
                Map.get(children_by_parent, column(parent, spec, child_cfg.parent_key), [])

              {rows, revs} = Enum.unzip(children)
              child_revs = revs |> Enum.reduce(%{}, &Map.merge(&2, &1))

              {Map.put(parent, rel_name, rows),
               Map.merge(crevs, prefix_rev_keys(rel_name, child_revs))}
            end)
            |> Enum.unzip()

          {:cont, {:ok, {next_parents, next_crevs}}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, {final_parents, final_crevs}} -> {:ok, {final_parents, revs, final_crevs}}
      {:error, _} = err -> err
    end
  end

  # The children of each parent, as `{row, revisions}` in primary key order.
  defp fetch_children_batch(_session, _spec, _child_cfg, [], _mode), do: {:ok, %{}}

  defp fetch_children_batch(session, _spec, %{link: :key} = child_cfg, parent_ids, mode) do
    child_key = child_cfg.child_key

    with {:ok, children} <- fetch_children(session, child_cfg, child_key, parent_ids, mode) do
      {:ok,
       Enum.group_by(
         children,
         fn {row, _revs} -> column(row, child_cfg.spec, child_key) end,
         fn {row, revs} -> {output(row), revs} end
       )}
    end
  end

  defp fetch_children_batch(session, spec, child_cfg, parent_ids, mode) do
    primary_key = child_cfg.spec.primary_key

    with {:ok, pairs} <- fetch_pairs(session, spec, child_cfg, parent_ids),
         child_ids = pairs |> Enum.map(&List.last/1) |> Enum.uniq(),
         {:ok, children} <- fetch_children(session, child_cfg, primary_key, child_ids, mode) do
      parents_of = Enum.group_by(pairs, &List.last/1, &hd/1)

      linked =
        for {row, revs} <- children, parent <- Map.get(parents_of, row[primary_key], []) do
          {parent, {output(row), revs}}
        end

      {:ok, Enum.group_by(linked, &elem(&1, 0), &elem(&1, 1))}
    end
  end

  # Which child belongs to which parent, by the association that Selecto joins.
  defp fetch_pairs(session, spec, child_cfg, parent_ids) do
    with {:ok, engine} <- joined(session, spec, child_cfg),
         {:ok, {pairs, _columns, _aliases}} <-
           engine
           |> Selecto.select([spec.primary_key, child_field(child_cfg)])
           |> Selecto.filter([{spec.primary_key, {:in, parent_ids}}])
           |> Selecto.execute() do
      {:ok,
       pairs |> Enum.map(&Enum.to_list/1) |> Enum.reject(&is_nil(List.last(&1))) |> Enum.uniq()}
    end
  end

  @doc "The query for the children that the association takes to one parent."
  @spec members(Session.t(), Spec.t(), map(), term()) ::
          {:ok, Selecto.t()} | {:error, Selecto.Error.t()}
  def members(session, spec, child_cfg, parent_id) do
    with {:ok, engine} <- joined(session, spec, child_cfg) do
      {:ok,
       engine
       |> Selecto.select([child_field(child_cfg)])
       |> Selecto.filter([{spec.primary_key, parent_id}])}
    end
  end

  @doc "Refuses keys of rows that are not among the parent's children."
  @spec ensure_members(Session.t(), Spec.t(), map(), term(), [term()]) ::
          :ok | {:error, Selecto.Error.t()}
  def ensure_members(session, spec, child_cfg, parent_id, keys) do
    with {:ok, pairs} <- fetch_pairs(session, spec, child_cfg, [parent_id]) do
      case keys -- Enum.map(pairs, &List.last/1) do
        [] ->
          :ok

        left ->
          Selecto.Repo.Error.error(
            :cardinality_mismatch,
            "a row is no longer in child collection '#{child_cfg.name}'",
            %{relationship: child_cfg.name, ids: left}
          )
      end
    end
  end

  defp child_field(child_cfg), do: "#{child_cfg.name}.#{child_cfg.spec.primary_key}"

  defp joined(session, spec, child_cfg) do
    %{name: name, link: {:association, _association}} = child_cfg
    joins = Map.get(spec.domain, :joins) || %{}
    join = Spec.find_by_string_key(joins, name) || %{type: :left, name: name}
    key = Enum.find(Map.keys(spec.domain.source.associations), &(to_string(&1) == name))
    domain = Map.put(spec.domain, :joins, %{key => Map.delete(join, :joins)})

    Session.engine(session, domain)
  end

  defp fetch_children(_session, _child_cfg, _key, [], _mode), do: {:ok, []}

  defp fetch_children(session, child_cfg, key, ids, mode) do
    spec = child_cfg.spec

    query = %Query{
      session: session,
      domain_key: spec.domain,
      filters: [{key, {:in, ids}}],
      orders: [{spec.primary_key, :asc}]
    }

    with {:ok, {rows, revs, nested_revs}} <-
           fetch_level(session, spec.domain, spec, query, mode) do
      {:ok,
       rows
       |> Enum.with_index()
       |> Enum.map(fn {row, idx} ->
         nested = Enum.at(nested_revs, idx, %{})
         rev = Enum.at(revs, idx)
         {row, if(rev, do: Map.put(nested, {[], row[spec.primary_key]}, rev), else: nested)}
       end)}
    end
  end

  defp column(row, spec, field),
    do: Map.get(row, if(field in spec.root_fields, do: field, else: {:link, field}))

  defp output(row), do: Map.filter(row, fn {key, _value} -> is_binary(key) end)

  defp prefix_rev_keys(rel_name, rev_map) do
    Map.new(rev_map, fn {{sub_path, cid}, rev} -> {{[rel_name | sub_path], cid}, rev} end)
  end

  defp build_select_plan(%Spec{} = spec) do
    entries =
      Enum.map(spec.root_fields, &{&1, {:root, &1}}) ++
        Enum.map(spec.link_fields, &{&1, {:root, {:link, &1}}}) ++
        Enum.map(Spec.named_expressions(spec.raw_selects), fn {expr, name} ->
          {expr, {:root, name}}
        end) ++
        Enum.flat_map(sorted(spec.rims), fn {name, rim} ->
          rim_select_entries([name], rim, spec.summary?)
        end)

    Enum.unzip(entries)
  end

  # A rim's primary key tells a missing rim from one of NULLs. In a summary it would
  # change which rows are the same.
  defp rim_select_entries(path, rim_spec, summary?) do
    prefix = Enum.join(path, ".")
    rim_pk = to_string(rim_spec.schema.primary_key)
    fields = if summary?, do: rim_spec.fields, else: Enum.uniq([rim_pk | rim_spec.fields])

    Enum.map(fields, &{"#{prefix}.#{&1}", {:rim, path, &1}}) ++
      Enum.flat_map(sorted(rim_spec.nested_rims), fn {name, nested} ->
        rim_select_entries(path ++ [name], nested, summary?)
      end)
  end

  defp sorted(map), do: Enum.sort_by(map, &elem(&1, 0))

  defp hydrate_row(values, col_plan, spec) do
    columns = col_plan |> Enum.zip(values) |> Map.new()
    root = for {{:root, name}, value} <- columns, into: %{}, do: {name, value}

    Enum.reduce(spec.rims, root, fn {name, rim}, row ->
      Map.put(row, name, hydrate_rim(columns, [name], rim))
    end)
  end

  # The rim's map, or nil if its row is missing: without a primary key, or, where
  # that was not selected, without any value.
  defp hydrate_rim(columns, path, rim) do
    nested =
      Map.new(rim.nested_rims, fn {name, nested} ->
        {name, hydrate_rim(columns, path ++ [name], nested)}
      end)

    row = Map.merge(Map.new(rim.fields, &{&1, columns[{:rim, path, &1}]}), nested)

    missing? =
      case Map.fetch(columns, {:rim, path, to_string(rim.schema.primary_key)}) do
        {:ok, key} -> is_nil(key)
        :error -> Enum.all?(row, fn {_name, value} -> is_nil(value) end)
      end

    if missing?, do: nil, else: row
  end

  defp has_row_revision?(domain) do
    is_map(get_in(domain, [:writes, :row_revision]))
  end

  defp apply_filters(selecto, []), do: selecto
  defp apply_filters(selecto, filters), do: Selecto.filter(selecto, filters)

  defp apply_group_by(selecto, []), do: selecto
  defp apply_group_by(selecto, fields), do: Selecto.group_by(selecto, fields)

  defp apply_orders(selecto, []), do: selecto
  defp apply_orders(selecto, orders), do: Selecto.order_by(selecto, orders)

  defp apply_limit(selecto, nil), do: selecto
  defp apply_limit(selecto, n), do: Selecto.limit(selecto, n)

  defp apply_offset(selecto, nil), do: selecto
  defp apply_offset(selecto, n), do: Selecto.offset(selecto, n)
end
