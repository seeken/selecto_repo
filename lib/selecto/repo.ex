defmodule Selecto.Repo do
  @moduledoc """
  Domain-governed repository for Selecto.

  Separates **read-only shaped projections** (`rows/1`, `row/1`, `find_row/2`)
  from **editable cones** (`as_cones/1`, `as_cone/1`, `find_cone/2`), while
  returning the exact same nested apex / rim / child-array shape for both.

  - Use `rows/1` / `find_row/2` for listings, views, and aggregate projections
    (returns plain maps with zero cone overhead). See `rows/1` for grouping and
    `distinct/2`.
  - Use `as_cone/1` / `find_cone/2` + `prepare_update_cone/3` / `update_cone/3`
    when loading an editable graph whose query selection defines its exact
    write boundary.
  """

  alias Selecto.Repo.{Cone, Error, Plan, Query, Session}
  alias Selecto.Repo.Cone.{Compiler, Diff, Loader}

  # Query composition ---------------------------------------------------------

  defdelegate from(session, domain_key), to: Query
  defdelegate select(query, fields), to: Query
  defdelegate where(query, filters), to: Query
  defdelegate order_by(query, spec), to: Query
  defdelegate order_by(query, field, dir), to: Query
  defdelegate group_by(query, fields), to: Query
  defdelegate distinct(query, flag \\ true), to: Query
  defdelegate limit(query, count), to: Query
  defdelegate offset(query, count), to: Query

  # Transactions --------------------------------------------------------------

  defdelegate transaction(session, fun), to: Session
  defdelegate transaction(session, anchor_domain, fun), to: Session

  # Read-only shaped projections (plain maps, same nested shape as cones) -----

  @doc """
  Executes a read-only shaped query returning plain nested maps (apex + rims + child lists).

  A row carries the root's primary key beside the selected fields, as a cone does.
  A summary carries only what was selected. A query is a summary if it has a
  `group_by/2`, selects an aggregate, or is `distinct/2`.

  - **Grouping:** a child collection can be selected if the parent field it is
    keyed by is grouped.
  - **Distinct:** returns each combination of the selected root and rim fields
    once. It can be ordered by selected fields only. Child collections need the
    primary key among the selected fields. Selected expressions, and grouped fields
    left out of a grouped selection, are refused with `:repo_invalid_argument`.
  - **Names:** each output needs its own name. A second one with the same name is
    refused with `:repo_invalid_argument`, naming the output. Repeating the same
    field or expression selects it once.
  """
  @spec rows(Query.t()) :: {:ok, [map()]} | {:error, Selecto.Error.t()}
  def rows(%Query{} = query), do: Loader.load_rows(query)

  @doc "Executes a read-only shaped query expecting zero or one row."
  @spec row(Query.t()) :: {:ok, map() | nil} | {:error, Selecto.Error.t()}
  def row(%Query{} = query) do
    case Loader.load_rows(Query.at_most(query, 2)) do
      {:ok, []} -> {:ok, nil}
      {:ok, [one]} -> {:ok, one}
      {:ok, _many} -> Error.error(:repo_multiple_matches, "more than one row matched query")
      {:error, _} = err -> err
    end
  end

  @doc "Executes a read-only shaped query expecting exactly one row."
  @spec row_or_fail(Query.t()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def row_or_fail(%Query{} = query) do
    case row(query) do
      {:ok, nil} -> Error.error(:repo_record_not_found, "no matching row found")
      {:ok, found} -> {:ok, found}
      {:error, _} = err -> err
    end
  end

  @doc "Finds a single read-only shaped row by primary key."
  @spec find_row(Query.t(), term()) :: {:ok, map() | nil} | {:error, Selecto.Error.t()}
  def find_row(%Query{} = query, id) do
    with {:ok, domain} <- Session.fetch_domain(query.session, query.domain_key) do
      pk = to_string(domain.source.primary_key)
      row(Query.where(query, {pk, id}))
    end
  end

  @doc "Finds a single read-only shaped row by primary key, failing with `:repo_record_not_found`."
  @spec find_row_or_fail(Query.t(), term()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def find_row_or_fail(%Query{} = query, id) do
    case find_row(query, id) do
      {:ok, nil} -> Error.error(:repo_record_not_found, "no row has that primary key", %{id: id})
      {:ok, found} -> {:ok, found}
      {:error, _} = err -> err
    end
  end

  # Editable cones ------------------------------------------------------------

  @doc "Loads editable cones whose query selection defines the exact write boundary."
  @spec as_cones(Query.t()) :: {:ok, [Cone.t()]} | {:error, Selecto.Error.t()}
  def as_cones(%Query{} = query), do: Loader.load_cones(query)

  @doc "Loads zero or one editable cone."
  @spec as_cone(Query.t()) :: {:ok, Cone.t() | nil} | {:error, Selecto.Error.t()}
  def as_cone(%Query{} = query) do
    case Loader.load_cones(Query.at_most(query, 2)) do
      {:ok, []} -> {:ok, nil}
      {:ok, [one]} -> {:ok, one}
      {:ok, _many} -> Error.error(:repo_multiple_matches, "more than one cone matched query")
      {:error, _} = err -> err
    end
  end

  @doc "Loads an editable cone by primary key (convenience for `find_cone/2`)."
  @spec as_cone(Query.t(), term()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  def as_cone(%Query{} = query, id), do: find_cone_or_fail(query, id)

  @doc "Loads exactly one editable cone, failing with `:repo_record_not_found`."
  @spec as_cone_or_fail(Query.t()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  def as_cone_or_fail(%Query{} = query) do
    case as_cone(query) do
      {:ok, nil} -> Error.error(:repo_record_not_found, "no matching cone found")
      {:ok, cone} -> {:ok, cone}
      {:error, _} = err -> err
    end
  end

  @doc "Finds an editable cone by primary key."
  @spec find_cone(Query.t(), term()) :: {:ok, Cone.t() | nil} | {:error, Selecto.Error.t()}
  def find_cone(%Query{} = query, id) do
    with {:ok, domain} <- Session.fetch_domain(query.session, query.domain_key) do
      pk = to_string(domain.source.primary_key)
      as_cone(Query.where(query, {pk, id}))
    end
  end

  @doc "Finds an editable cone by primary key, failing with `:repo_record_not_found`."
  @spec find_cone_or_fail(Query.t(), term()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  def find_cone_or_fail(%Query{} = query, id) do
    case find_cone(query, id) do
      {:ok, nil} -> Error.error(:repo_record_not_found, "no cone has that primary key", %{id: id})
      {:ok, cone} -> {:ok, cone}
      {:error, _} = err -> err
    end
  end

  # Governed cone writes ------------------------------------------------------

  @doc """
  Creates a root row and optional owned child rows atomically in one transaction.

  Each owned relationship takes a list of rows or a `%{create: rows}` map. Their
  `bind_on_create` fields and `max_items` hold as they do for `update_cone/3`.

  ## Options
  - `:bind` - host-injected creation fields per relationship, e.g.
    `%{shifts: %{shift_type_id: 3}}`
  """
  @spec create_cone(Session.t(), atom() | String.t() | map(), map(), keyword()) ::
          {:ok, map()} | {:error, Selecto.Error.t()}
  def create_cone(%Session{} = session, domain_key, attrs, opts \\ [])
      when is_map(attrs) and is_list(opts) do
    with {:ok, domain} <- Session.fetch_domain(session, domain_key),
         {:ok, engine} <- Session.engine(session, domain, :write),
         {:ok, attrs} <- Diff.prepare_create(domain, attrs, opts),
         {:ok, result} <-
           engine
           |> SelectoUpdato.new()
           |> SelectoUpdato.insert(attrs)
           |> SelectoUpdato.execute() do
      {:ok, List.first(result.rows) || %{}}
    end
  end

  @doc "Prepares a previewable, validated `Selecto.Repo.Plan` for updating `cone`."
  @spec prepare_update_cone(Cone.t(), map(), keyword()) ::
          {:ok, Plan.t()} | {:error, Selecto.Error.t()}
  defdelegate prepare_update_cone(cone, edit, opts \\ []), to: Compiler, as: :prepare

  @doc "Previews the compiled SQL statements and diff for a prepared `Plan` without writing."
  @spec preview(Plan.t()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  defdelegate preview(plan), to: Compiler

  @doc "Executes a prepared `Plan` atomically and reloads the updated `Cone`."
  @spec execute(Plan.t()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  defdelegate execute(plan), to: Compiler

  @doc "Prepares and executes a governed cone update in one call."
  @spec update_cone(Cone.t(), map(), keyword()) :: {:ok, Cone.t()} | {:error, Selecto.Error.t()}
  def update_cone(%Cone{} = cone, edit, opts \\ []) do
    with {:ok, plan} <- prepare_update_cone(cone, edit, opts) do
      execute(plan)
    end
  end
end
