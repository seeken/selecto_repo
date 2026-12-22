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

  @spec where(t(), map() | keyword() | tuple() | list()) :: t()
  def where(%__MODULE__{} = query, filters) when is_map(filters) do
    tuples = Enum.map(filters, fn {k, v} -> {to_string(k), v} end)
    %{query | filters: query.filters ++ tuples}
  end

  def where(%__MODULE__{} = query, filters) when is_list(filters) do
    tuples =
      Enum.map(filters, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        other -> other
      end)

    %{query | filters: query.filters ++ tuples}
  end

  def where(%__MODULE__{} = query, filter) when is_tuple(filter) do
    normalized =
      case filter do
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        {k, op, v} when is_atom(k) -> {Atom.to_string(k), op, v}
        other -> other
      end

    %{query | filters: query.filters ++ [normalized]}
  end

  @spec order_by(t(), term()) :: t()
  def order_by(%__MODULE__{} = query, specs) when is_list(specs) do
    %{query | orders: query.orders ++ Enum.map(specs, &normalize_order/1)}
  end

  def order_by(%__MODULE__{} = query, spec) do
    %{query | orders: query.orders ++ [normalize_order(spec)]}
  end

  @spec order_by(t(), atom() | String.t(), :asc | :desc | String.t()) :: t()
  def order_by(%__MODULE__{} = query, field, dir) do
    %{query | orders: query.orders ++ [{to_string(field), normalize_dir(dir)}]}
  end

  @spec group_by(t(), [term()] | term()) :: t()
  def group_by(%__MODULE__{} = query, fields) when is_list(fields) do
    %{query | group_by: query.group_by ++ Enum.map(fields, &to_string/1)}
  end

  def group_by(%__MODULE__{} = query, field) do
    %{query | group_by: query.group_by ++ [to_string(field)]}
  end

  @spec distinct(t(), boolean()) :: t()
  def distinct(%__MODULE__{} = query, flag \\ true) when is_boolean(flag) do
    %{query | distinct: flag}
  end

  @spec limit(t(), non_neg_integer()) :: t()
  def limit(%__MODULE__{} = query, count) when is_integer(count) and count >= 0 do
    %{query | limit: count}
  end

  @spec offset(t(), non_neg_integer()) :: t()
  def offset(%__MODULE__{} = query, count) when is_integer(count) and count >= 0 do
    %{query | offset: count}
  end

  defp normalize_order({field, dir}), do: {to_string(field), normalize_dir(dir)}

  defp normalize_order(field) when is_atom(field) or is_binary(field),
    do: {to_string(field), :asc}

  defp normalize_order(other), do: other

  defp normalize_dir(:desc), do: :desc
  defp normalize_dir("desc"), do: :desc
  defp normalize_dir("DESC"), do: :desc
  defp normalize_dir(_), do: :asc
end
