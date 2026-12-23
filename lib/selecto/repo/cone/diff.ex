defmodule Selecto.Repo.Cone.Diff do
  @moduledoc """
  Pure diff engine comparing an incoming cone edit payload against a loaded
  `Selecto.Repo.Cone`'s baseline and write boundary.

  Enforces every cone governance invariant before any SQL is generated:
  - Read-only to-one rims fail closed (`:repo_relationship_not_writable`, `:rim_read_only`)
  - Unselected relationships fail closed (`:repo_relationship_not_selected`)
  - Unselected or non-updatable fields fail closed (`:repo_field_not_updatable`)
  - Identity, tenant scope, and parent FK reassignments fail closed
  - Omitting a baseline child from a flat list NEVER implicitly deletes
    (`:repo_child_omitted` unless `full_set: true` AND `:full_set` mode declared)
  - `append_only` relationships refuse `update` and `delete` (`:mode_append_only`)
  - Host-bound `bind_on_create` fields fail closed if supplied by the client, and
    `max_items` caps each collection, at every level and on cone creation too
  - Type-aware equality prevents phantom diffs on `"1.50"` vs `1.5` or `Decimal`,
    and on a date or time given as ISO 8601 text or with another precision
  - Unedited echoes produce a no-op diff (`noop?: true`)
  """

  alias Selecto.Repo.{Cone, Error}
  alias Selecto.Repo.Cone.Spec

  @type child_delta :: %{
          create: [map()],
          update: [map()],
          delete: [map()]
        }

  @type t :: %__MODULE__{
          root_changes: map(),
          children: %{String.t() => child_delta()},
          row_revision: String.t() | nil,
          noop?: boolean()
        }

  defstruct root_changes: %{}, children: %{}, row_revision: nil, noop?: true

  @doc """
  Compute a validated `%Diff{}` for `cone` and incoming `edit` map.

  ## Options
  - `:if_match` - client-supplied row revision token
  - `:require_if_match` - when `true`, refuse missing revision with `:row_revision_required`
  - `:full_set` - when `true`, allow flat-list omission to emit deletes if the
    relationship declares `:full_set` in `write.modes` and `:delete` in `allowed_ops`
  - `:bind` - host-injected creation fields per relationship, e.g.
    `%{shifts: %{shift_type_id: 3, attendee_id: 10}}`
  """
  @spec diff(Cone.t(), map(), keyword()) :: {:ok, t()} | {:error, Selecto.Error.t()}
  def diff(%Cone{} = cone, edit, opts \\ []) when is_map(edit) and is_list(opts) do
    edit_map = stringify_keys(edit)

    with {:ok, token, clean_edit} <- check_root_revision(cone, edit_map, opts),
         {:ok, root_changes, child_deltas} <-
           diff_node(
             cone.domain,
             cone.spec,
             cone.baseline,
             clean_edit,
             [],
             cone.child_revisions,
             opts
           ) do
      noop? = map_size(root_changes) == 0 and map_size(child_deltas) == 0

      {:ok,
       %__MODULE__{
         root_changes: root_changes,
         children: child_deltas,
         row_revision: token,
         noop?: noop?
       }}
    end
  end

  @doc """
  Check the owned children in the `attrs` of a new root row of `domain`, at every
  level, and add the host's `:bind` values to them.

  Refuses client values for `bind_on_create` fields and collections larger than
  their `max_items`. A relationship takes a list of rows or a `%{create: rows}`
  map (a single row for cardinality `:one`); any other shape is refused.
  """
  @spec prepare_create(map(), map(), keyword()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def prepare_create(domain, attrs, opts \\ []) when is_map(attrs) and is_list(opts),
    do: prepare_create_row(domain, attrs, [], opts)

  defp prepare_create_row(domain, attrs, path, opts) do
    relationships = get_in(domain, [:writes, :relationships]) || %{}
    names = Enum.map(Map.keys(attrs), &to_string/1)

    Enum.reduce_while(attrs, {:ok, attrs}, fn {key, value}, {:ok, acc} ->
      name = to_string(key)

      case Spec.find_by_string_key(relationships, name) do
        %{} = rel_spec ->
          with :ok <- check_named_once(names, name, path),
               {:ok, prepared} <-
                 prepare_create_collection(rel_spec, name, value, path ++ [name], opts) do
            {:cont, {:ok, Map.put(acc, key, prepared)}}
          else
            {:error, _} = err -> {:halt, err}
          end

        nil ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp check_named_once(names, name, path) do
    if Enum.count(names, &(&1 == name)) == 1 do
      :ok
    else
      Error.error(:repo_invalid_argument, "relationship '#{name}' is given more than once", %{
        relationship: name,
        path: path
      })
    end
  end

  defp prepare_create_collection(rel_spec, name, value, path, opts) do
    case created_rows(value, Map.get(rel_spec, :cardinality, :many)) do
      {:ok, rows, rewrap} ->
        bound_fields = resolve_bound_on_create(rel_spec, name, opts)
        host_binds = resolve_host_binds(name, opts)
        child_domain = Map.get(rel_spec, :domain) || %{}

        with :ok <- check_max_items(rel_spec, name, length(rows), path),
             {:ok, prepared} <-
               map_ok(rows, fn row ->
                 row = Map.new(row, fn {k, v} -> {to_string(k), v} end)

                 with :ok <- check_not_bound(row, bound_fields, name, path),
                      {:ok, row} <- prepare_create_row(child_domain, row, path, opts) do
                   {:ok, Map.merge(row, host_binds)}
                 end
               end) do
          {:ok, rewrap.(prepared)}
        end

      :error ->
        Error.error(
          :repo_invalid_argument,
          "new children in '#{name}' must be a list of maps or a %{create: [...]} map",
          %{relationship: name, path: path}
        )
    end
  end

  # The rows a relationship value creates, and how to put them back in its shape.
  defp created_rows(rows, _cardinality) when is_list(rows) do
    if Enum.all?(rows, &created_row?/1), do: {:ok, rows, & &1}, else: :error
  end

  defp created_rows(%{} = value, cardinality) when not is_struct(value) do
    case Map.to_list(value) do
      [{key, rows}] when key in [:create, "create"] and is_list(rows) ->
        with {:ok, rows, _rewrap} <- created_rows(rows, cardinality),
             do: {:ok, rows, &%{key => &1}}

      _ ->
        if cardinality in [:one, "one"] and created_row?(value) and not wrapped?(value),
          do: {:ok, [value], &hd/1},
          else: :error
    end
  end

  defp created_rows(nil, cardinality) when cardinality in [:one, "one"],
    do: {:ok, [], fn [] -> nil end}

  defp created_rows(_value, _cardinality), do: :error

  # Keys by which Selecto takes a single map for a wrapper around the row, whose
  # fields would then go unchecked.
  @wrapper_keys ~w(mode value items set create update delete upsert link unlink)

  defp wrapped?(value), do: Enum.any?(Map.keys(value), &(to_string(&1) in @wrapper_keys))

  # `$operation` marks a wrapper around a row, which would hide the row's fields.
  defp created_row?(row) when is_map(row) and not is_struct(row),
    do: not Enum.any?(Map.keys(row), &(to_string(&1) == "$operation"))

  defp created_row?(_row), do: false

  defp map_ok(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      {:error, _} = err -> err
    end
  end

  defp check_not_bound(row, bound_fields, rel_name, path) do
    case Enum.find(bound_fields, &Map.has_key?(row, &1)) do
      nil ->
        :ok

      field ->
        Error.error(
          :repo_field_not_updatable,
          "field '#{field}' is host-bound on new '#{rel_name}' rows and cannot be supplied by the client",
          %{field: field, relationship: rel_name, reason: :host_bound_field, path: path}
        )
    end
  end

  defp check_root_revision(%Cone{} = cone, edit_map, opts) do
    rev_spec = get_in(cone.domain, [:writes, :row_revision])
    domain_required? = is_map(rev_spec) and Map.get(rev_spec, :required) in [true, 1, "1"]
    require_if_match? = Keyword.get(opts, :require_if_match, false) == true or domain_required?

    {payload_rev, clean_edit} = pop_revision(edit_map)

    token =
      case Keyword.fetch(opts, :if_match) do
        {:ok, nil} -> payload_rev
        {:ok, ""} -> payload_rev
        {:ok, val} -> val
        :error -> payload_rev
      end

    cond do
      require_if_match? and is_nil(token) ->
        Error.error(
          :row_revision_required,
          "a row revision token (if_match) is required for this update"
        )

      not is_nil(token) and not is_nil(cone.row_revision) and token != cone.row_revision ->
        Error.error(
          :stale_revision,
          "supplied row revision does not match the loaded cone revision"
        )

      true ->
        effective_token = token || cone.row_revision
        {:ok, effective_token, clean_edit}
    end
  end

  defp diff_node(domain, %Spec{} = spec, baseline, edit_map, path, child_revs, opts) do
    pk = spec.primary_key
    tenant_field = tenant_field_name(domain)
    source_fields = domain.source.fields |> Enum.map(&to_string/1) |> MapSet.new()
    field_types = columns_type_map(domain)
    write_fields = get_in(domain, [:writes, :fields]) || %{}
    write_rels = get_in(domain, [:writes, :relationships]) || %{}
    assocs = get_in(domain, [:source, :associations]) || %{}

    Enum.reduce_while(edit_map, {:ok, {%{}, %{}}}, fn {key, val}, {:ok, {scalars, kids}} ->
      cond do
        key == pk ->
          base_id = Map.get(baseline, pk)

          if values_equal?(base_id, val, Map.get(field_types, pk)) do
            {:cont, {:ok, {scalars, kids}}}
          else
            {:halt,
             Error.error(:repo_identity_change, "primary key '#{pk}' cannot be changed", %{
               field: pk,
               path: path
             })}
          end

        not is_nil(tenant_field) and key == tenant_field ->
          base_t = Map.get(baseline, tenant_field)

          if values_equal?(base_t, val, Map.get(field_types, tenant_field)) do
            {:cont, {:ok, {scalars, kids}}}
          else
            {:halt,
             Error.error(
               :repo_scope_change_forbidden,
               "tenant scope field '#{tenant_field}' cannot be modified",
               %{field: tenant_field, path: path}
             )}
          end

        Map.has_key?(spec.rims, key) or to_one_assoc?(assocs, key) ->
          base_rim = Map.get(baseline, key)

          if maps_equal?(base_rim, val) do
            {:cont, {:ok, {scalars, kids}}}
          else
            {:halt,
             Error.error(
               :repo_relationship_not_writable,
               "to-one rim '#{key}' is read-only and cannot be mutated",
               %{relationship: key, reason: :rim_read_only, path: path}
             )}
          end

        Map.has_key?(spec.children, key) ->
          child_cfg = Map.fetch!(spec.children, key)

          case diff_child_collection(
                 child_cfg,
                 Map.get(baseline, key, []),
                 val,
                 path ++ [key],
                 child_revs,
                 opts
               ) do
            {:ok, nil} -> {:cont, {:ok, {scalars, kids}}}
            {:ok, delta} -> {:cont, {:ok, {scalars, Map.put(kids, key, delta)}}}
            {:error, _} = err -> {:halt, err}
          end

        not is_nil(Spec.find_by_string_key(write_rels, key)) or
            not is_nil(Spec.find_by_string_key(assocs, key)) ->
          {:halt,
           Error.error(
             :repo_relationship_not_selected,
             "relationship '#{key}' was not selected in this cone and cannot be modified",
             %{relationship: key, path: path}
           )}

        MapSet.member?(source_fields, key) ->
          base_val = Map.get(baseline, key)
          # A cone never has a withheld field, so any value for one is a change.
          withheld? = key in Selecto.Domain.Redaction.root_fields(domain)

          if not withheld? and values_equal?(base_val, val, Map.get(field_types, key)) do
            {:cont, {:ok, {scalars, kids}}}
          else
            check_field_updatable(key, spec, write_fields, path, withheld?)
            |> case do
              :ok -> {:cont, {:ok, {Map.put(scalars, key, val), kids}}}
              {:error, _} = err -> {:halt, err}
            end
          end

        true ->
          {:halt,
           Error.error(:repo_unknown_field, "unknown field '#{key}'", %{field: key, path: path})}
      end
    end)
    |> case do
      {:ok, {scalars, kids}} -> {:ok, scalars, kids}
      {:error, _} = err -> err
    end
  end

  defp check_field_updatable(field, %Spec{} = spec, write_fields, path, withheld?) do
    fspec = Spec.find_by_string_key(write_fields, field)

    cond do
      not withheld? and not MapSet.member?(spec.selected_root_fields, field) ->
        Error.error(
          :repo_field_not_updatable,
          "field '#{field}' was not selected in this cone and cannot be updated",
          %{field: field, reason: :not_selected, path: path}
        )

      not is_map(fspec) or Map.get(fspec, :updatable) != true or
          Map.get(fspec, :immutable) == true ->
        Error.error(
          :repo_field_not_updatable,
          "field '#{field}' is not updatable by domain policy",
          %{field: field, path: path}
        )

      true ->
        :ok
    end
  end

  defp diff_child_collection(child_cfg, baseline_rows, input, path, child_revs, opts) do
    rel_name = child_cfg.name

    cond do
      not child_cfg.writable? ->
        Error.error(
          :repo_relationship_not_writable,
          "relationship '#{rel_name}' is not writable",
          %{relationship: rel_name, path: path}
        )

      is_map(input) ->
        diff_wrapped_delta(child_cfg, baseline_rows, input, path, child_revs, opts)

      is_list(input) ->
        diff_flat_list(child_cfg, baseline_rows, input, path, child_revs, opts)

      true ->
        Error.error(
          :repo_invalid_argument,
          "relationship '#{rel_name}' must be a list or a %{create, update, delete} delta map",
          %{relationship: rel_name, path: path}
        )
    end
  end

  defp diff_wrapped_delta(child_cfg, baseline_rows, input, path, child_revs, opts) do
    rel_name = child_cfg.name
    allowed_keys = MapSet.new(["create", "update", "delete"])
    unknown = input |> Map.keys() |> Enum.reject(&MapSet.member?(allowed_keys, &1))

    if unknown != [] do
      Error.error(
        :repo_invalid_argument,
        "unsupported delta keys #{inspect(unknown)} for relationship '#{rel_name}'",
        %{relationship: rel_name, keys: unknown, path: path}
      )
    else
      creates = Map.get(input, "create", [])
      updates = Map.get(input, "update", [])
      deletes = Map.get(input, "delete", [])

      if not (is_list(creates) and is_list(updates) and is_list(deletes)) do
        Error.error(
          :repo_invalid_argument,
          "create, update, and delete delta entries must be lists",
          %{relationship: rel_name, path: path}
        )
      else
        build_child_delta(
          child_cfg,
          baseline_rows,
          creates,
          updates,
          deletes,
          path,
          child_revs,
          opts
        )
      end
    end
  end

  defp diff_flat_list(child_cfg, baseline_rows, items, path, child_revs, opts) do
    pk = child_cfg.spec.primary_key
    rel_name = child_cfg.name
    modes = relationship_modes(child_cfg.rel_spec)
    allowed_ops = relationship_ops(child_cfg.rel_spec)

    baseline_by_id = Map.new(baseline_rows, &{canonical_id(Map.get(&1, pk)), &1})

    classified =
      Enum.reduce_while(items, {:ok, {[], [], MapSet.new()}}, fn item,
                                                                 {:ok, {c_acc, u_acc, seen}} ->
        if not is_map(item) do
          {:halt,
           Error.error(:repo_invalid_argument, "child entry for '#{rel_name}' must be a map", %{
             relationship: rel_name,
             path: path
           })}
        else
          id = Map.get(item, pk)

          if is_nil(id) do
            {:cont, {:ok, {c_acc ++ [item], u_acc, seen}}}
          else
            cid = canonical_id(id)

            cond do
              MapSet.member?(seen, cid) ->
                {:halt,
                 Error.error(
                   :repo_duplicate_identity,
                   "duplicate identity #{inspect(id)} in '#{rel_name}'",
                   %{relationship: rel_name, id: id, path: path}
                 )}

              not Map.has_key?(baseline_by_id, cid) ->
                {:halt,
                 Error.error(
                   :repo_unknown_child_identity,
                   "child identity #{inspect(id)} is not part of this cone's '#{rel_name}' baseline",
                   %{relationship: rel_name, id: id, path: path}
                 )}

              true ->
                {:cont, {:ok, {c_acc, u_acc ++ [item], MapSet.put(seen, cid)}}}
            end
          end
        end
      end)

    case classified do
      {:error, _} = err ->
        err

      {:ok, {creates, updates, seen_ids}} ->
        missing_ids =
          baseline_rows
          |> Enum.map(&Map.get(&1, pk))
          |> Enum.reject(&MapSet.member?(seen_ids, canonical_id(&1)))

        full_set_opt? = Keyword.get(opts, :full_set, false) == true

        cond do
          missing_ids != [] and (not full_set_opt? or :full_set not in modes) ->
            Error.error(
              :repo_child_omitted,
              "baseline children #{inspect(missing_ids)} were omitted from '#{rel_name}'; use an explicit delete delta or full_set mode",
              %{relationship: rel_name, missing_ids: missing_ids, path: path}
            )

          missing_ids != [] and :delete not in allowed_ops ->
            Error.error(
              :repo_relationship_delete_forbidden,
              "deleting children from '#{rel_name}' is not allowed by domain policy",
              %{relationship: rel_name, path: path}
            )

          true ->
            deletes = Enum.map(missing_ids, &%{pk => &1})

            build_child_delta(
              child_cfg,
              baseline_rows,
              creates,
              updates,
              deletes,
              path,
              child_revs,
              opts
            )
        end
    end
  end

  defp build_child_delta(
         child_cfg,
         baseline_rows,
         creates,
         updates,
         deletes,
         path,
         child_revs,
         opts
       ) do
    rel_name = child_cfg.name
    pk = child_cfg.spec.primary_key
    allowed_ops = relationship_ops(child_cfg.rel_spec)
    modes = relationship_modes(child_cfg.rel_spec)
    append_only_only? = :append_only in modes and :delta not in modes and :full_set not in modes
    baseline_by_id = Map.new(baseline_rows, &{canonical_id(Map.get(&1, pk)), &1})

    with {:ok, compiled_creates} <-
           compile_creates(child_cfg, creates, allowed_ops, path, opts),
         {:ok, compiled_updates} <-
           compile_updates(
             child_cfg,
             updates,
             baseline_by_id,
             allowed_ops,
             append_only_only?,
             path,
             child_revs,
             opts
           ),
         {:ok, compiled_deletes} <-
           compile_deletes(
             child_cfg,
             deletes,
             baseline_by_id,
             allowed_ops,
             append_only_only?,
             path,
             child_revs
           ),
         :ok <-
           check_max_items(
             child_cfg.rel_spec,
             rel_name,
             length(baseline_rows) + length(compiled_creates) - length(compiled_deletes),
             path
           ) do
      if compiled_creates == [] and compiled_updates == [] and compiled_deletes == [] do
        {:ok, nil}
      else
        {:ok,
         %{
           create: compiled_creates,
           update: compiled_updates,
           delete: compiled_deletes
         }}
      end
    end
  end

  defp compile_creates(_child_cfg, [], _allowed_ops, _path, _opts), do: {:ok, []}

  defp compile_creates(child_cfg, creates, allowed_ops, path, opts) do
    rel_name = child_cfg.name

    if :insert not in allowed_ops do
      Error.error(
        :repo_relationship_not_writable,
        "creating children in '#{rel_name}' is not allowed by domain policy",
        %{relationship: rel_name, operation: :insert, path: path}
      )
    else
      child_domain = child_cfg.domain
      child_key = child_cfg.child_key
      tenant_field = tenant_field_name(child_domain)
      write_fields = get_in(child_domain, [:writes, :fields]) || %{}
      source_fields = child_domain.source.fields |> Enum.map(&to_string/1) |> MapSet.new()
      assocs = get_in(child_domain, [:source, :associations]) || %{}
      bound_fields = resolve_bound_on_create(child_cfg.rel_spec, rel_name, opts)
      host_binds = resolve_host_binds(rel_name, opts)

      Enum.reduce_while(creates, {:ok, []}, fn item, {:ok, acc} ->
        if not is_map(item) do
          {:halt,
           Error.error(:repo_invalid_argument, "created child in '#{rel_name}' must be a map", %{
             relationship: rel_name,
             path: path
           })}
        else
          {_rev, clean_item} = pop_revision(item)

          case validate_create_item(
                 clean_item,
                 child_cfg,
                 child_key,
                 tenant_field,
                 source_fields,
                 write_fields,
                 assocs,
                 bound_fields,
                 host_binds,
                 path
               ) do
            {:ok, prepared} -> {:cont, {:ok, acc ++ [prepared]}}
            {:error, _} = err -> {:halt, err}
          end
        end
      end)
    end
  end

  defp validate_create_item(
         item,
         child_cfg,
         child_key,
         tenant_field,
         source_fields,
         write_fields,
         assocs,
         bound_fields,
         host_binds,
         path
       ) do
    rel_name = child_cfg.name

    with :ok <- check_not_bound(item, bound_fields, rel_name, path),
         :ok <-
           Enum.reduce_while(item, :ok, fn {k, _v}, :ok ->
             cond do
               k == child_key ->
                 {:halt,
                  Error.error(
                    :repo_parent_reassignment_forbidden,
                    "parent foreign key '#{child_key}' is managed by the cone and cannot be supplied",
                    %{field: child_key, relationship: rel_name, path: path}
                  )}

               not is_nil(tenant_field) and k == tenant_field ->
                 {:halt,
                  Error.error(
                    :repo_scope_change_forbidden,
                    "tenant scope field '#{tenant_field}' cannot be supplied on child creation",
                    %{field: tenant_field, relationship: rel_name, path: path}
                  )}

               Map.has_key?(child_cfg.spec.rims, k) or to_one_assoc?(assocs, k) ->
                 {:halt,
                  Error.error(
                    :repo_relationship_not_writable,
                    "to-one rim '#{k}' is read-only and cannot be supplied on create",
                    %{relationship: k, reason: :rim_read_only, path: path}
                  )}

               MapSet.member?(source_fields, k) ->
                 fspec = Spec.find_by_string_key(write_fields, k)

                 if is_map(fspec) and Map.get(fspec, :insertable) == true do
                   {:cont, :ok}
                 else
                   {:halt,
                    Error.error(
                      :repo_field_not_updatable,
                      "field '#{k}' is not insertable on '#{rel_name}'",
                      %{field: k, relationship: rel_name, path: path}
                    )}
                 end

               true ->
                 {:halt,
                  Error.error(:repo_unknown_field, "unknown field '#{k}' on '#{rel_name}'", %{
                    field: k,
                    relationship: rel_name,
                    path: path
                  })}
             end
           end) do
      merged = Map.merge(item, host_binds)
      {:ok, merged}
    end
  end

  defp compile_updates(
         _child_cfg,
         [],
         _baseline_by_id,
         _allowed_ops,
         _append_only_only?,
         _path,
         _child_revs,
         _opts
       ),
       do: {:ok, []}

  defp compile_updates(
         child_cfg,
         updates,
         baseline_by_id,
         allowed_ops,
         append_only_only?,
         path,
         child_revs,
         opts
       ) do
    rel_name = child_cfg.name
    pk = child_cfg.spec.primary_key
    child_key = child_cfg.child_key
    child_types = columns_type_map(child_cfg.domain)

    Enum.reduce_while(updates, {:ok, {[], MapSet.new()}}, fn item, {:ok, {acc, seen}} ->
      id = if is_map(item), do: Map.get(item, pk), else: nil
      cid = canonical_id(id)

      cond do
        not is_map(item) ->
          {:halt,
           Error.error(:repo_invalid_argument, "updated child in '#{rel_name}' must be a map", %{
             relationship: rel_name,
             path: path
           })}

        is_nil(id) ->
          {:halt,
           Error.error(
             :repo_invalid_identity,
             "updated child in '#{rel_name}' requires primary key '#{pk}'",
             %{relationship: rel_name, field: pk, path: path}
           )}

        MapSet.member?(seen, cid) ->
          {:halt,
           Error.error(
             :repo_duplicate_identity,
             "duplicate child identity #{inspect(id)} in '#{rel_name}'",
             %{relationship: rel_name, id: id, path: path}
           )}

        not Map.has_key?(baseline_by_id, cid) ->
          {:halt,
           Error.error(
             :repo_unknown_child_identity,
             "child identity #{inspect(id)} is not in '#{rel_name}' baseline",
             %{relationship: rel_name, id: id, path: path}
           )}

        true ->
          base_row = Map.fetch!(baseline_by_id, cid)
          {supplied_rev, clean_item} = pop_revision(item)
          # The loaded id, whose type the revisions are keyed by and the write needs.
          loaded_id = Map.get(base_row, pk)
          expected_rev = Map.get(child_revs, {path, loaded_id})

          cond do
            not is_nil(supplied_rev) and not is_nil(expected_rev) and supplied_rev != expected_rev ->
              {:halt,
               Error.error(
                 :stale_revision,
                 "child row revision mismatch on '#{rel_name}' id #{inspect(id)}",
                 %{relationship: rel_name, id: id, path: path}
               )}

            Map.has_key?(clean_item, child_key) and
                not values_equal?(
                  Map.get(base_row, child_key),
                  Map.get(clean_item, child_key),
                  Map.get(child_types, child_key)
                ) ->
              {:halt,
               Error.error(
                 :repo_parent_reassignment_forbidden,
                 "cannot reassign child '#{rel_name}' parent foreign key '#{child_key}'",
                 %{relationship: rel_name, field: child_key, id: id, path: path}
               )}

            true ->
              case diff_node(
                     child_cfg.domain,
                     child_cfg.spec,
                     base_row,
                     Map.drop(clean_item, [child_key, pk]),
                     path,
                     child_revs,
                     opts
                   ) do
                {:ok, scalars, nested_kids} ->
                  if map_size(scalars) == 0 and map_size(nested_kids) == 0 do
                    {:cont, {:ok, {acc, MapSet.put(seen, cid)}}}
                  else
                    cond do
                      append_only_only? ->
                        {:halt,
                         Error.error(
                           :repo_relationship_not_writable,
                           "relationship '#{rel_name}' is append-only and does not permit updates",
                           %{relationship: rel_name, reason: :mode_append_only, path: path}
                         )}

                      :update not in allowed_ops ->
                        {:halt,
                         Error.error(
                           :repo_relationship_not_writable,
                           "updating children in '#{rel_name}' is not allowed by domain policy",
                           %{relationship: rel_name, operation: :update, path: path}
                         )}

                      true ->
                        entry =
                          scalars
                          |> Map.merge(nested_kids)
                          |> Map.put(pk, loaded_id)
                          |> put_revision(child_cfg.domain, supplied_rev || expected_rev)

                        {:cont, {:ok, {acc ++ [entry], MapSet.put(seen, cid)}}}
                    end
                  end

                {:error, _} = err ->
                  {:halt, err}
              end
          end
      end
    end)
    |> case do
      {:ok, {compiled, _seen}} -> {:ok, compiled}
      {:error, _} = err -> err
    end
  end

  defp compile_deletes(
         _child_cfg,
         [],
         _baseline_by_id,
         _allowed_ops,
         _append_only_only?,
         _path,
         _child_revs
       ),
       do: {:ok, []}

  defp compile_deletes(
         child_cfg,
         deletes,
         baseline_by_id,
         allowed_ops,
         append_only_only?,
         path,
         child_revs
       ) do
    rel_name = child_cfg.name
    pk = child_cfg.spec.primary_key

    cond do
      append_only_only? ->
        Error.error(
          :repo_relationship_not_writable,
          "relationship '#{rel_name}' is append-only and does not permit deletes",
          %{relationship: rel_name, reason: :mode_append_only, path: path}
        )

      :delete not in allowed_ops ->
        Error.error(
          :repo_relationship_delete_forbidden,
          "deleting children from '#{rel_name}' is not allowed by domain policy",
          %{relationship: rel_name, path: path}
        )

      true ->
        Enum.reduce_while(deletes, {:ok, {[], MapSet.new()}}, fn entry, {:ok, {acc, seen}} ->
          {id, supplied_rev} =
            case entry do
              %{} = m ->
                {rev, clean} = pop_revision(m)
                {Map.get(clean, pk), rev}

              scalar ->
                {scalar, nil}
            end

          cid = canonical_id(id)
          loaded_id = baseline_by_id |> Map.get(cid, %{}) |> Map.get(pk)
          expected_rev = Map.get(child_revs, {path, loaded_id})

          cond do
            is_nil(id) ->
              {:halt,
               Error.error(
                 :repo_invalid_identity,
                 "delete entry in '#{rel_name}' requires primary key '#{pk}'",
                 %{relationship: rel_name, field: pk, path: path}
               )}

            MapSet.member?(seen, cid) ->
              {:halt,
               Error.error(
                 :repo_duplicate_identity,
                 "duplicate delete identity #{inspect(id)} in '#{rel_name}'",
                 %{relationship: rel_name, id: id, path: path}
               )}

            not Map.has_key?(baseline_by_id, cid) ->
              {:halt,
               Error.error(
                 :repo_unknown_child_identity,
                 "child identity #{inspect(id)} is not in '#{rel_name}' baseline",
                 %{relationship: rel_name, id: id, path: path}
               )}

            not is_nil(supplied_rev) and not is_nil(expected_rev) and supplied_rev != expected_rev ->
              {:halt,
               Error.error(
                 :stale_revision,
                 "child row revision mismatch on delete for '#{rel_name}' id #{inspect(id)}",
                 %{relationship: rel_name, id: id, path: path}
               )}

            true ->
              entry =
                put_revision(%{pk => loaded_id}, child_cfg.domain, supplied_rev || expected_rev)

              {:cont, {:ok, {acc ++ [entry], MapSet.put(seen, cid)}}}
          end
        end)
        |> case do
          {:ok, {compiled, _seen}} -> {:ok, compiled}
          {:error, _} = err -> err
        end
    end
  end

  # A child write is checked against the revision its cone was loaded with, as the
  # root is. Selecto refuses a revision on a domain that declares none.
  defp put_revision(entry, domain, revision) do
    if is_nil(revision) or not is_map(get_in(domain, [:writes, :row_revision])),
      do: entry,
      else: Map.put(entry, "$row_revision", revision)
  end

  defp check_max_items(rel_spec, rel_name, final_count, path) do
    max = Map.get(rel_spec, :max_items)

    if is_integer(max) and final_count > max do
      Error.error(
        :repo_invalid_argument,
        "relationship '#{rel_name}' exceeds maximum of #{max} items",
        %{relationship: rel_name, max_items: max, actual: final_count, path: path}
      )
    else
      :ok
    end
  end

  @doc false
  # Rows that others added since the cone was loaded count as well. The write holds
  # the root row, so once it is done the reloaded collections are final.
  def check_written_items(%Spec{} = spec, deltas, row, path \\ []) do
    Enum.reduce_while(deltas, :ok, fn {name, delta}, :ok ->
      child = Map.fetch!(spec.children, name)
      rows = Map.get(row, name, [])
      path = path ++ [name]

      with :ok <- check_added_items(child, delta, length(rows), path),
           :ok <- check_nested_items(child, delta, rows, path) do
        {:cont, :ok}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_added_items(_child, %{create: []}, _count, _path), do: :ok

  defp check_added_items(child, _delta, count, path),
    do: check_max_items(child.rel_spec, child.name, count, path)

  defp check_nested_items(child, delta, rows, path) do
    primary_key = child.spec.primary_key

    Enum.reduce_while(delta.update, :ok, fn entry, :ok ->
      nested = Map.take(entry, Map.keys(child.spec.children))
      row = Enum.find(rows, %{}, &(&1[primary_key] == entry[primary_key]))

      case check_written_items(child.spec, nested, row, path) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp resolve_bound_on_create(rel_spec, rel_name, opts) do
    declared = rel_spec |> Map.get(:bind_on_create) |> List.wrap() |> Enum.map(&to_string/1)
    Enum.uniq(declared ++ Map.keys(resolve_host_binds(rel_name, opts)))
  end

  defp resolve_host_binds(rel_name, opts) do
    opts
    |> Keyword.get(:bind, %{})
    |> fetch_rel_map(rel_name)
  end

  defp fetch_rel_map(map, rel_name) when is_map(map) do
    case Spec.find_by_string_key(map, rel_name) do
      %{} = sub -> stringify_keys(sub)
      _ -> %{}
    end
  end

  defp fetch_rel_map(_, _), do: %{}

  defp relationship_ops(rel_spec) do
    rel_spec
    |> Map.get(:allowed_ops, [])
    |> Enum.map(&normalize_op/1)
  end

  defp relationship_modes(rel_spec) do
    modes = get_in(rel_spec, [:write, :modes]) || [:delta, :append_only]
    Enum.map(modes, &normalize_mode/1)
  end

  defp normalize_op(op) when op in [:insert, "insert"], do: :insert
  defp normalize_op(op) when op in [:update, "update"], do: :update
  defp normalize_op(op) when op in [:delete, "delete"], do: :delete
  defp normalize_op(other), do: other

  defp normalize_mode(m) when m in [:delta, "delta"], do: :delta
  defp normalize_mode(m) when m in [:append_only, "append_only"], do: :append_only
  defp normalize_mode(m) when m in [:full_set, "full_set"], do: :full_set
  defp normalize_mode(other), do: other

  defp pop_revision(map) when is_map(map) do
    {rev1, m1} = Map.pop(map, "$row_revision")
    {rev2, m2} = Map.pop(m1, "_row_revision")
    {rev1 || rev2, m2}
  end

  defp to_one_assoc?(assocs, key) do
    case Spec.find_by_string_key(assocs, key) do
      %{} = assoc -> Map.get(assoc, :cardinality, :one) != :many
      _ -> false
    end
  end

  defp tenant_field_name(domain) do
    tf =
      get_in(domain, [:writes, :scope, :tenant, :field]) ||
        get_in(domain, [:source, :tenant_field])

    if is_nil(tf), do: nil, else: to_string(tf)
  end

  defp columns_type_map(domain) do
    (get_in(domain, [:source, :columns]) || %{})
    |> Map.new(fn {k, v} -> {to_string(k), Map.get(v, :type)} end)
  end

  @doc false
  def values_equal?(a, b, _type) when a === b, do: true
  def values_equal?(nil, nil, _type), do: true
  def values_equal?(nil, _b, _type), do: false
  def values_equal?(_a, nil, _type), do: false

  def values_equal?(a, b, type) when type in [:integer, :bigint, :decimal, :float, :number] do
    case {to_decimal(a), to_decimal(b)} do
      {{:ok, da}, {:ok, db}} -> Decimal.compare(da, db) == :eq
      _ -> a == b
    end
  end

  def values_equal?(a, b, :boolean) do
    normalize_bool(a) == normalize_bool(b)
  end

  def values_equal?(a, b, type)
      when is_struct(a, DateTime) or is_struct(b, DateTime) or
             type in [:utc_datetime, :utc_datetime_usec],
      do: same_time?(a, b, &to_instant/1, DateTime)

  def values_equal?(a, b, type)
      when is_struct(a, NaiveDateTime) or is_struct(b, NaiveDateTime) or
             type in [:naive_datetime, :naive_datetime_usec],
      do: same_time?(a, b, &to_naive/1, NaiveDateTime)

  def values_equal?(a, b, type)
      when is_struct(a, Time) or is_struct(b, Time) or type in [:time, :time_usec],
      do: same_time?(a, b, &parse_time(&1, Time), Time)

  def values_equal?(a, b, type) when is_struct(a, Date) or is_struct(b, Date) or type == :date,
    do: same_time?(a, b, &parse_time(&1, Date), Date)

  def values_equal?(%Decimal{} = a, b, _type) do
    case to_decimal(b) do
      {:ok, db} -> Decimal.compare(a, db) == :eq
      _ -> false
    end
  end

  def values_equal?(a, %Decimal{} = b, _type) do
    case to_decimal(a) do
      {:ok, da} -> Decimal.compare(da, b) == :eq
      _ -> false
    end
  end

  def values_equal?(a, b, _type) when is_number(a) and is_number(b), do: a == b
  def values_equal?(a, b, _type), do: a == b

  defp same_time?(a, b, parse, module) do
    case {parse.(a), parse.(b)} do
      {{:ok, a}, {:ok, b}} -> module.compare(a, b) == :eq
      _ -> a == b
    end
  end

  defp parse_time(%module{} = value, module), do: {:ok, value}
  defp parse_time(value, module) when is_binary(value), do: module.from_iso8601(value)
  defp parse_time(_value, _module), do: :error

  # An instant stored without an offset, as SQLite does, is in UTC.
  defp to_instant(%DateTime{} = value), do: {:ok, value}

  defp to_instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, instant, _offset} ->
        {:ok, instant}

      {:error, :missing_offset} ->
        value |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive("Etc/UTC")

      {:error, _} ->
        :error
    end
  end

  defp to_instant(_value), do: :error

  # Text with an offset is an instant, not a naive time.
  defp to_naive(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _instant, _offset} -> :error
      _ -> NaiveDateTime.from_iso8601(value)
    end
  end

  defp to_naive(value), do: parse_time(value, NaiveDateTime)

  defp to_decimal(%Decimal{} = d), do: {:ok, d}
  defp to_decimal(n) when is_integer(n), do: {:ok, Decimal.new(n)}
  defp to_decimal(n) when is_float(n), do: {:ok, Decimal.from_float(n)}

  defp to_decimal(s) when is_binary(s) do
    case Decimal.parse(String.trim(s)) do
      {d, ""} -> {:ok, d}
      _ -> :error
    end
  end

  defp to_decimal(_), do: :error

  defp normalize_bool(v) when v in [true, 1, "1", "true", "t"], do: {:bool, true}
  defp normalize_bool(v) when v in [false, 0, "0", "false", "f"], do: {:bool, false}
  defp normalize_bool(v), do: {:raw, v}

  defp maps_equal?(nil, nil), do: true

  defp maps_equal?(%{} = a, %{} = b) do
    sa = stringify_keys(a)
    sb = stringify_keys(b)

    Map.keys(sa) |> Enum.sort() == Map.keys(sb) |> Enum.sort() and
      Enum.all?(sa, fn {k, v} ->
        bv = Map.get(sb, k)

        if is_map(v) and is_map(bv),
          do: maps_equal?(v, bv),
          else: values_equal?(v, bv, nil)
      end)
  end

  defp maps_equal?(_, _), do: false

  # An id compares by its text, so 10 and "10" are the same child.
  defp canonical_id(nil), do: nil
  defp canonical_id(v) when is_list(v) or is_tuple(v), do: {:invalid, v}
  defp canonical_id(%{} = v) when not is_struct(v), do: {:invalid, v}
  defp canonical_id(v), do: to_string(v)

  defp stringify_keys(%Decimal{} = d), do: d
  defp stringify_keys(%Date{} = d), do: d
  defp stringify_keys(%DateTime{} = d), do: d
  defp stringify_keys(%NaiveDateTime{} = d), do: d
  defp stringify_keys(%Time{} = t), do: t

  defp stringify_keys(%{} = map) when not is_struct(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_keys(v)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(other), do: other
end
