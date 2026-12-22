defmodule Selecto.Repo.Cone.Compiler do
  @moduledoc """
  Compiles a validated `Selecto.Repo.Cone.Diff` into a `Selecto.Repo.Plan`
  backed by a governed `SelectoUpdato` operation (using `SelectoUpdato.anchor/2`
  for child-only edits so untouched parents emit zero `UPDATE` statements).
  """

  alias Selecto.Repo.{Cone, Plan, Query, Session}
  alias Selecto.Repo.Cone.{Diff, Loader}

  @spec prepare(Cone.t(), map(), keyword()) :: {:ok, Plan.t()} | {:error, Selecto.Error.t()}
  def prepare(%Cone{} = cone, edit, opts \\ []) when is_map(edit) and is_list(opts) do
    session = Keyword.fetch!(opts, :session)
    diff_opts = Keyword.put_new(opts, :registry, session.registry)

    with {:ok, diff} <- Diff.diff(cone, edit, diff_opts) do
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
           {:ok, reloaded} <- reload_cone(tx_session, cone) do
        reloaded
      else
        {:error, error} ->
          Selecto.rollback(tx_session.tx_engine, error)
      end
    end)
  end

  defp build_operation(%Cone{} = cone, %Diff{} = diff, %Session{} = session) do
    with {:ok, engine} <- Session.engine(session, cone.domain) do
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

      {:ok, op}
    end
  end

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

  defp reload_cone(session, %Cone{} = cone) do
    pk = cone.spec.primary_key

    query = %Query{
      session: session,
      domain_key: cone.domain_key,
      selected: reconstruct_selected(cone.spec),
      filters: [{pk, cone.id} | strip_pk_filters(cone.query_filters, pk)]
    }

    case Loader.load_cones(query) do
      {:ok, [fresh]} ->
        {:ok, fresh}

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

  defp strip_pk_filters(filters, pk) do
    Enum.reject(filters, fn
      {field, _val} -> to_string(field) == pk
      _ -> false
    end)
  end
end
