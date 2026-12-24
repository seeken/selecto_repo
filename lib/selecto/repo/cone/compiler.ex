defmodule Selecto.Repo.Cone.Compiler do
  @moduledoc """
  Compiles a validated `Selecto.Repo.Cone.Diff` into a `Selecto.Repo.Plan`
  backed by a governed `SelectoUpdato` operation (using `SelectoUpdato.anchor/2`
  for child-only edits so untouched parents emit zero `UPDATE` statements).
  """

  alias Selecto.Repo.{Cone, Plan, Query, Session}
  alias Selecto.Repo.Cone.{Diff, Loader, Spec}
  alias Selecto.Write.Members

  @spec prepare(Cone.t(), map(), keyword()) :: {:ok, Plan.t()} | {:error, Selecto.Error.t()}
  def prepare(%Cone{} = cone, edit, opts \\ []) when is_map(edit) and is_list(opts) do
    session = Keyword.fetch!(opts, :session)

    with {:ok, diff} <- Diff.diff(cone, edit, opts) do
      if diff.noop? do
        {:ok, %Plan{cone: cone, session: session, diff: diff, operation: nil, noop?: true}}
      else
        with {:ok, operation} <- build_operation(cone, diff, session) do
          {:ok,
           %Plan{
             cone: cone,
             session: session,
             diff: diff,
             operation: operation,
             noop?: false
           }}
        end
      end
    end
  end

  @spec preview(Plan.t()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def preview(%Plan{noop?: true, diff: diff}) do
    {:ok,
     %{
       noop: true,
       statements: [],
       root_changes: diff.root_changes,
       children: diff.children
     }}
  end

  def preview(%Plan{operation: operation, diff: diff}) do
    with {:ok, preview} <- SelectoUpdato.preview(operation) do
      {:ok,
       %{
         noop: false,
         statements: preview.statements,
         metadata: preview.metadata,
         root_changes: diff.root_changes,
         children: diff.children
       }}
    end
  end

  @spec execute(Plan.t()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  def execute(%Plan{noop?: true, cone: cone}), do: {:ok, cone}

  def execute(%Plan{cone: cone, session: session, diff: diff}) do
    Session.transaction(session, cone.domain_key, fn tx_session ->
      with {:ok, operation} <- build_operation(cone, diff, tx_session),
           {:ok, _result} <- SelectoUpdato.execute(operation),
           {:ok, reloaded} <- reload_cone(tx_session, cone),
           :ok <- Diff.check_written_items(cone.spec, diff.children, reloaded.value) do
        reloaded
      else
        {:error, error} ->
          Selecto.rollback(tx_session.tx_engine, error)
      end
    end)
  end

  defp build_operation(%Cone{} = cone, %Diff{} = diff, %Session{} = session) do
    with {:ok, engine} <- Session.engine(session, cone.domain, :write) do
      pk = cone.spec.primary_key
      nested_payload = build_nested_payload(diff.children)

      op =
        SelectoUpdato.new(engine)
        |> SelectoUpdato.filter({pk, cone.id})
        |> maybe_row_revision(diff.row_revision)

      op =
        if map_size(diff.root_changes) > 0 do
          SelectoUpdato.update(op, Map.merge(diff.root_changes, nested_payload))
        else
          SelectoUpdato.anchor(op, nested_payload)
        end

      with {:ok, members} <- members(session, cone.spec, [], [{cone.id, diff.children}]),
           do: {:ok, %{op | members: members}}
    end
  end

  # A write below a parent holds each child against the `where` and the `conditions` of
  # its association by itself. An association with a scope key or a table in between is
  # put into the child's statement here, which so sees what others committed since the load.
  defp members(session, spec, path, parents) do
    edits = for {id, deltas} <- parents, {name, delta} <- deltas, do: {id, name, delta, deltas}

    Enum.reduce_while(edits, {:ok, []}, fn {parent_id, name, delta, deltas}, {:ok, acc} ->
      child = Map.fetch!(spec.children, name)
      path = path ++ [name]
      nested = Map.keys(child.spec.children)
      parents = for row <- delta.update, do: {row[child.spec.primary_key], Map.take(row, nested)}
      rejoined? = Enum.any?(deltas, fn {other, _} -> joins?(child, spec.children[other]) end)

      with {:ok, own} <- own_members(session, spec, child, path, parent_id, delta, rejoined?),
           {:ok, below} <- members(session, child.spec, path, parents) do
        {:cont, {:ok, acc ++ own ++ below}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp own_members(_session, _spec, %{link: :key}, _path, _parent_id, _delta, _rejoined?),
    do: {:ok, []}

  defp own_members(session, spec, child, path, parent_id, delta, rejoined?) do
    key = child.spec.primary_key
    keys = Enum.map(delta.update ++ delta.delete, & &1[key])

    cond do
      keys == [] or Spec.conditions_only?(child) ->
        {:ok, []}

      # The same update writes the table in between too, perhaps before the children.
      rejoined? ->
        with :ok <- Loader.ensure_members(session, spec, child, parent_id, keys), do: {:ok, []}

      true ->
        with {:ok, query} <- Loader.members(session, spec, child, parent_id),
             {:ok, members} <- Members.new(query),
             do: {:ok, [%{path: path, field: key, keys: keys, members: members}]}
    end
  end

  # Whether the rows of `other` are those between the parent and the child.
  defp joins?(%{link: {:association, association}}, other) do
    case association[:through] || association[:join_through] do
      nil ->
        false

      %{} = through ->
        table(through[:table] || through["table"]) == table(other.domain.source.source_table)

      name ->
        table(name) == table(other.domain.source.source_table)
    end
  end

  defp joins?(_child, _other), do: false

  defp table(name), do: name |> to_string() |> String.split(".") |> List.last()

  defp build_nested_payload(children_map) do
    Map.new(children_map, fn {rel_name, delta} ->
      entry =
        %{}
        |> maybe_put_nonempty(:create, delta.create)
        |> maybe_put_nonempty(:update, Enum.map(delta.update, &normalize_nested_entry/1))
        |> maybe_put_nonempty(:delete, delta.delete)

      {rel_name, entry}
    end)
  end

  defp normalize_nested_entry(map) when is_map(map) do
    Map.new(map, fn
      {k, %{create: _, update: _, delete: _} = nested_delta} ->
        {k,
         %{}
         |> maybe_put_nonempty(:create, nested_delta.create)
         |> maybe_put_nonempty(:update, Enum.map(nested_delta.update, &normalize_nested_entry/1))
         |> maybe_put_nonempty(:delete, nested_delta.delete)}

      {k, v} ->
        {k, v}
    end)
  end

  defp maybe_put_nonempty(map, _key, []), do: map
  defp maybe_put_nonempty(map, key, list), do: Map.put(map, key, list)

  defp maybe_row_revision(op, nil), do: op
  defp maybe_row_revision(op, token), do: SelectoUpdato.row_revision(op, token)

  # By primary key only: the write may have changed a field the cone was found by.
  # The session's tenant scope still applies.
  defp reload_cone(session, %Cone{} = cone) do
    query = %Query{
      session: session,
      domain_key: cone.domain_key,
      selected: reconstruct_selected(cone.spec),
      filters: [{cone.spec.primary_key, cone.id}]
    }

    case Loader.load_cones(query) do
      {:ok, [fresh]} ->
        {:ok, %{fresh | query_filters: cone.query_filters}}

      {:ok, []} ->
        Selecto.Repo.Error.error(:repo_record_not_found, "updated cone could not be reloaded")

      {:ok, _many} ->
        Selecto.Repo.Error.error(:repo_multiple_matches, "multiple rows matched reloaded cone")

      {:error, _} = err ->
        err
    end
  end

  defp reconstruct_selected(spec, prefix \\ []) do
    root =
      spec.selected_root_fields
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.map(&join_path(prefix, &1))

    rims =
      spec.rims
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {name, rim_spec} ->
        reconstruct_rim_selected(rim_spec, prefix ++ [name])
      end)

    kids =
      spec.children
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {name, child_cfg} ->
        reconstruct_selected(child_cfg.spec, prefix ++ [name])
      end)

    root ++ rims ++ kids
  end

  defp reconstruct_rim_selected(rim_spec, prefix) do
    own = Enum.map(rim_spec.fields, &join_path(prefix, &1))

    nested =
      rim_spec.nested_rims
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {name, sub} ->
        reconstruct_rim_selected(sub, prefix ++ [name])
      end)

    own ++ nested
  end

  defp join_path([], field), do: field
  defp join_path(prefix, field), do: Enum.join(prefix ++ [field], ".")
end
