defmodule Selecto.Repo.Cone.Loader do
  @moduledoc """
  Constant-queries-per-level loader for both read-only shaped rows (`load_rows/1`)
  and editable cones (`load_cones/1`).

  Level 0 queries the root table plus all selected to-one rims in a single SQL
  statement (capturing `row_revisions` atomically when declared). Each selected
  to-many child relationship loads in a single batched `IN` query per depth
  level — zero N+1 queries.
  """

  alias Selecto.Repo.{Cone, Query, Session}
  alias Selecto.Repo.Cone.Spec

  @spec load_rows(Query.t()) :: {:ok, [map()]} | {:error, Selecto.Error.t()}
  def load_rows(%Query{} = query) do
    with {:ok, domain} <- Session.fetch_domain(query.session, query.domain_key),
         {:ok, spec} <- Spec.build(domain, query, :rows),
         {:ok, {items, _revs, _child_revs}} <-
           fetch_level(query.session, domain, spec, query, :rows) do
      {:ok, items}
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
        |> apply_group_by(query.group_by)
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
        parents = Enum.map(raw_rows, &hydrate_row(&1, col_plan))
        load_children_recursive(session, parents, revs, spec, mode)
      end
    end
  end

  defp load_children_recursive(_session, [], revs, _spec, _mode),
    do: {:ok, {[], revs, []}}

  defp load_children_recursive(_session, parents, revs, %Spec{children: children}, _mode)
       when map_size(children) == 0 do
    {:ok, {parents, revs, List.duplicate(%{}, length(parents))}}
  end

  defp load_children_recursive(session, parents, revs, %Spec{children: children} = spec, mode) do
    init_child_revs = List.duplicate(%{}, length(parents))

    children
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.reduce_while({:ok, {parents, init_child_revs}}, fn {rel_name, child_cfg},
                                                               {:ok, {acc_parents, acc_crevs}} ->
      parent_key = child_cfg.parent_key
      child_key = child_cfg.child_key

      parent_ids =
        acc_parents
        |> Enum.map(&Map.get(&1, parent_key))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      case fetch_children_batch(session, child_cfg, parent_ids, mode) do
        {:ok, {grouped_rows, grouped_revs}} ->
          {next_parents, next_crevs} =
            acc_parents
            |> Enum.zip(acc_crevs)
            |> Enum.map(fn {parent, crev_map} ->
              pid = Map.get(parent, parent_key)
              kid_rows = Map.get(grouped_rows, pid, [])

              # Strip synthetic child_key if not explicitly requested by caller
              cleaned_kids =
                if MapSet.member?(child_cfg.spec.selected_root_fields, child_key) or
                     child_key == child_cfg.spec.primary_key do
                  kid_rows
                else
                  Enum.map(kid_rows, &Map.delete(&1, child_key))
                end

              kid_rev_entries = Map.get(grouped_revs, pid, %{})
              merged_crevs = Map.merge(crev_map, prefix_rev_keys(rel_name, kid_rev_entries))
              {Map.put(parent, rel_name, cleaned_kids), merged_crevs}
            end)
            |> Enum.unzip()

          {:cont, {:ok, {next_parents, next_crevs}}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, {final_parents, final_crevs}} ->
        # Strip synthetic parent_key only if not primary_key and not requested
        cleaned = strip_synthetic_root_keys(final_parents, spec)
        {:ok, {cleaned, revs, final_crevs}}

      {:error, _} = err ->
        err
    end
  end

  defp fetch_children_batch(_session, _child_cfg, [], _mode), do: {:ok, {%{}, %{}}}

  defp fetch_children_batch(session, child_cfg, parent_ids, mode) do
    child_spec = child_cfg.spec
    child_domain = child_cfg.domain
    child_key = child_cfg.child_key

    child_query = %Query{
      session: session,
      domain_key: child_domain,
      filters: [{child_key, {:in, parent_ids}}],
      orders: [{child_spec.primary_key, :asc}]
    }

    with {:ok, {child_items, child_revs, nested_crevs}} <-
           fetch_level(session, child_domain, child_spec, child_query, mode) do
      {grouped_rows, grouped_revs} =
        child_items
        |> Enum.with_index()
        |> Enum.reduce({%{}, %{}}, fn {item, idx}, {rows_acc, revs_acc} ->
          fk = Map.get(item, child_key)
          cid = Map.get(item, child_spec.primary_key)
          rev = Enum.at(child_revs, idx)
          nested_rev = Enum.at(nested_crevs, idx, %{})

          rows_acc = Map.update(rows_acc, fk, [item], &(&1 ++ [item]))

          entry_revs =
            nested_rev
            |> then(fn m -> if is_nil(rev), do: m, else: Map.put(m, {[], cid}, rev) end)

          revs_acc =
            if map_size(entry_revs) > 0 do
              Map.update(revs_acc, fk, entry_revs, &Map.merge(&1, entry_revs))
            else
              revs_acc
            end

          {rows_acc, revs_acc}
        end)

      {:ok, {grouped_rows, grouped_revs}}
    end
  end

  defp prefix_rev_keys(rel_name, rev_map) do
    Map.new(rev_map, fn {{sub_path, cid}, rev} -> {{[rel_name | sub_path], cid}, rev} end)
  end

  defp build_select_plan(%Spec{} = spec) do
    root_entries = Enum.map(spec.root_fields, fn f -> {f, {:root, f}} end)

    raw_entries =
      spec.raw_selects
      |> Enum.with_index()
      |> Enum.map(fn {expr, idx} -> {expr, {:raw, raw_alias(expr, idx)}} end)

    rim_entries =
      spec.rims
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {rel_name, rim_spec} ->
        rim_select_entries([rel_name], rim_spec)
      end)

    all = root_entries ++ raw_entries ++ rim_entries
    {Enum.map(all, &elem(&1, 0)), Enum.map(all, &elem(&1, 1))}
  end

  defp rim_select_entries(path, rim_spec) do
    prefix = Enum.join(path, ".")
    rim_pk = to_string(rim_spec.schema.primary_key)
    fields = if rim_pk in rim_spec.fields, do: rim_spec.fields, else: [rim_pk | rim_spec.fields]

    own =
      Enum.map(fields, fn f ->
        {"#{prefix}.#{f}", {:rim, path, f, f in rim_spec.fields, f == rim_pk}}
      end)

    nested =
      rim_spec.nested_rims
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {sub_name, sub_spec} ->
        rim_select_entries(path ++ [sub_name], sub_spec)
      end)

    own ++ nested
  end

  defp hydrate_row(values, col_plan) do
    {root_map, rim_buckets} =
      Enum.zip(values, col_plan)
      |> Enum.reduce({%{}, %{}}, fn
        {val, {:root, field}}, {rmap, rbuckets} ->
          {Map.put(rmap, field, val), rbuckets}

        {val, {:raw, key}}, {rmap, rbuckets} ->
          {Map.put(rmap, key, val), rbuckets}

        {val, {:rim, path, field, requested?, pk?}}, {rmap, rbuckets} ->
          entry = %{field: field, value: val, requested?: requested?, pk?: pk?}
          {rmap, Map.update(rbuckets, path, [entry], &(&1 ++ [entry]))}
      end)

    # Assemble rims deepest-first so nested rims attach cleanly to parent rims,
    # and NULL FKs (all nil values / nil PK) become `nil`.
    assembled_rims =
      rim_buckets
      |> Map.keys()
      |> Enum.sort_by(&length/1, :desc)
      |> Enum.reduce(%{}, fn path, acc ->
        entries = Map.fetch!(rim_buckets, path)
        pk_entry = Enum.find(entries, & &1.pk?)
        all_nil? = Enum.all?(entries, &is_nil(&1.value))
        absent? = all_nil? or (not is_nil(pk_entry) and is_nil(pk_entry.value))

        rim_val =
          if absent? do
            nil
          else
            base =
              entries
              |> Enum.filter(& &1.requested?)
              |> Map.new(&{&1.field, &1.value})

            # Attach any direct child nested rims under this path
            prefix_len = length(path) + 1

            Enum.reduce(acc, base, fn {sub_path, sub_val}, m ->
              if length(sub_path) == prefix_len and Enum.take(sub_path, length(path)) == path do
                Map.put(m, List.last(sub_path), sub_val)
              else
                m
              end
            end)
          end

        Map.put(acc, path, rim_val)
      end)

    Enum.reduce(assembled_rims, root_map, fn
      {[top_rel], rim_val}, acc -> Map.put(acc, top_rel, rim_val)
      _nested, acc -> acc
    end)
  end

  defp strip_synthetic_root_keys(rows, _spec), do: rows

  defp raw_alias({:as, _expr, alias_name}, _idx), do: to_string(alias_name)
  defp raw_alias({:field, _expr, alias_name}, _idx), do: to_string(alias_name)
  defp raw_alias({op, field}, _idx) when is_atom(op) and is_binary(field), do: "#{op}_#{field}"
  defp raw_alias({op, field}, _idx) when is_atom(op) and is_atom(field), do: "#{op}_#{field}"
  defp raw_alias(_expr, idx), do: "expr_#{idx}"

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
