defmodule Selecto.Repo.Query do
  @moduledoc """
  Immutable query builder shared by read-only shaped projections (`rows/1`,
  `find_row/2`) and editable cones (`as_cones/1`, `find_cone/2`).
  """

  alias Selecto.Repo.Session

  @type t :: %__MODULE__{
          session: Session.t(),
          domain_key: atom() | String.t() | map(),
          selected: [term()],
          filters: [term()],
          orders: [term()],
          group_by: [term()],
          distinct: boolean(),
          limit: non_neg_integer() | nil,
          offset: non_neg_integer() | nil
        }

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  @enforce_keys [:session, :domain_key]
  defstruct [
    :session,
    :domain_key,
    selected: [],
    filters: [],
    orders: [],
    group_by: [],
    distinct: false,
    limit: nil,
    offset: nil
  ]

  @spec from(Session.t(), atom() | String.t() | map()) :: t()
  def from(%Session{} = session, domain_key) do
    %__MODULE__{session: session, domain_key: domain_key}
  end

  @spec select(t(), [term()] | term()) :: t()
  def select(%__MODULE__{} = query, fields) when is_list(fields) do
    %{query | selected: query.selected ++ fields}
  end

  def select(%__MODULE__{} = query, field) do
    %{query | selected: query.selected ++ [field]}
  end

  @doc """
  Adds conditions, all of which must hold: `{field, value}`, a filter from `Selecto.Expr`,
  or a map or list of these. A field is an atom or a string, also inside `:and`, `:or` and
  `:not`.

      Repo.where(query, status: "open")
      Repo.where(query, {:or, [status: "open", status: "new"]})
      Repo.where(query, Selecto.Expr.related_exists("lines"))

  An atom that names a filter, as `:or` before a list does, is that filter. Give a field of
  such a name as a string.
  """
  @spec where(t(), map() | keyword() | tuple() | list()) :: t()
  def where(%__MODULE__{} = query, filters) when is_map(filters),
    do: where(query, Map.to_list(filters))

  def where(%__MODULE__{} = query, filters) when is_list(filters),
    do: %{query | filters: query.filters ++ Enum.map(filters, &normalize_filter/1)}

  def where(%__MODULE__{} = query, filter) when is_tuple(filter), do: where(query, [filter])

  @doc """
  Sorts by a field, `{field, direction}`, `direction: field`, a sort from `Selecto.Expr`, or a
  list of these. A field alone sorts ascending.

  A direction is `:asc`, `:desc`, or one of these with `_nulls_first` or `_nulls_last`. Its name
  as a string works too, in any case. Any other direction raises `ArgumentError`.
  """
  @spec order_by(t(), term()) :: t()
  def order_by(%__MODULE__{} = query, specs) when is_list(specs) do
    %{query | orders: query.orders ++ Enum.map(specs, &normalize_order/1)}
  end

  def order_by(%__MODULE__{} = query, spec) do
    %{query | orders: query.orders ++ [normalize_order(spec)]}
  end

  @spec order_by(t(), term(), atom() | String.t()) :: t()
  def order_by(%__MODULE__{} = query, field, dir) do
    case direction(dir) do
      {:ok, dir} -> %{query | orders: query.orders ++ [{order_field(field), dir}]}
      :error -> invalid_direction!(dir)
    end
  end

  @spec group_by(t(), [term()] | term()) :: t()
  def group_by(%__MODULE__{} = query, fields) when is_list(fields) do
    %{query | group_by: query.group_by ++ Enum.map(fields, &to_string/1)}
  end

  def group_by(%__MODULE__{} = query, field) do
    %{query | group_by: query.group_by ++ [to_string(field)]}
  end

  @doc "Returns each combination of the selected fields once. See `Selecto.Repo.rows/1`."
  @spec distinct(t(), boolean()) :: t()
  def distinct(%__MODULE__{} = query, flag \\ true) when is_boolean(flag) do
    %{query | distinct: flag}
  end

  @spec limit(t(), non_neg_integer()) :: t()
  def limit(%__MODULE__{} = query, count) when is_integer(count) and count >= 0 do
    %{query | limit: count}
  end

  @doc false
  # Lowers the limit to `count`, and keeps a smaller one.
  def at_most(%__MODULE__{limit: limit} = query, count),
    do: %{query | limit: min(limit || count, count)}

  @spec offset(t(), non_neg_integer()) :: t()
  def offset(%__MODULE__{} = query, count) when is_integer(count) and count >= 0 do
    %{query | offset: count}
  end

  # Filters of three parts or, for `:exists`, two, that do not start with a field.
  @operators [
    :related_exists,
    :exists,
    :array_contains,
    :array_contained,
    :array_overlap,
    :array_eq,
    :json_path_exists,
    :udf
  ]

  defp normalize_filter({op, filters}) when op in [:and, :or] and is_list(filters),
    do: {op, Enum.map(filters, &normalize_filter/1)}

  defp normalize_filter({:not, filter}) when is_tuple(filter),
    do: {:not, normalize_filter(filter)}

  defp normalize_filter({:exists, %Selecto{}} = filter), do: filter
  defp normalize_filter({:related_exists, _path} = filter), do: filter
  defp normalize_filter({op, _, _} = filter) when op in @operators, do: filter
  defp normalize_filter({field, value}) when is_atom(field), do: {Atom.to_string(field), value}

  defp normalize_filter({field, op, value}) when is_atom(field),
    do: {Atom.to_string(field), op, value}

  defp normalize_filter(filter), do: filter

  # `{field, direction}`, or `direction: field` as in a keyword list.
  defp normalize_order({field, dir}) do
    case {direction(dir), field} do
      {{:ok, dir}, _field} -> {order_field(field), dir}
      {:error, field} when field in @directions -> {order_field(dir), field}
      {:error, _field} -> invalid_direction!(dir)
    end
  end

  defp normalize_order(field) when is_atom(field) or is_binary(field),
    do: {to_string(field), :asc}

  defp normalize_order(other), do: other

  defp order_field(field) when is_atom(field), do: Atom.to_string(field)
  defp order_field(field), do: field

  defp direction(dir) when dir in @directions, do: {:ok, dir}

  defp direction(dir) when is_binary(dir) do
    name = String.downcase(dir)
    Enum.find_value(@directions, :error, &(Atom.to_string(&1) == name && {:ok, &1}))
  end

  defp direction(_dir), do: :error

  defp invalid_direction!(dir) do
    raise ArgumentError,
          "unknown sort direction #{inspect(dir)}, expected one of " <>
            Enum.map_join(@directions, ", ", &inspect/1)
  end
end
