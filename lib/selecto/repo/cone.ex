defmodule Selecto.Repo.Cone do
  @moduledoc """
  An editable governed cone loaded from a `Selecto.Repo.Query`.

  Holds the loaded nested map (`value`), the immutable baseline snapshot used
  for diffing (`baseline`), the parsed write-boundary `spec`, the root and
  per-child concurrency revision tokens, and the list of `updatable_relationships`
  reachable from the query's selection.
  """

  alias Selecto.Repo.Cone.Spec

  @type t :: %__MODULE__{
          domain_key: atom() | String.t() | map(),
          domain: map(),
          spec: Spec.t(),
          id: term(),
          value: map(),
          baseline: map(),
          row_revision: String.t() | nil,
          child_revisions: map(),
          updatable_relationships: [String.t()],
          query_filters: [term()]
        }

  @enforce_keys [:domain_key, :domain, :spec, :id, :value, :baseline]
  defstruct [
    :domain_key,
    :domain,
    :spec,
    :id,
    :value,
    :baseline,
    row_revision: nil,
    child_revisions: %{},
    updatable_relationships: [],
    query_filters: []
  ]

  @doc "Returns the plain JSON-ready nested cone map (apex + rims + child arrays)."
  @spec as_map(t()) :: map()
  def as_map(%__MODULE__{value: value}), do: value

  @doc "Returns the root row revision token, or `nil` when the domain has no `row_revision`."
  @spec token(t()) :: String.t() | nil
  def token(%__MODULE__{row_revision: rev}), do: rev

  @doc "Returns the loaded to-one rim map for `name`, or `nil` when the FK is NULL."
  @spec rim(t(), atom() | String.t()) :: map() | nil
  def rim(%__MODULE__{value: value}, name), do: Map.get(value, to_string(name))

  @doc "Returns the loaded to-many children list for `name`."
  @spec children(t(), atom() | String.t()) :: [map()]
  def children(%__MODULE__{value: value}, name), do: Map.get(value, to_string(name), [])
end
