defmodule Selecto.Repo.Plan do
  @moduledoc """
  A prepared, previewable cone mutation plan.

  Built by `Selecto.Repo.prepare_update_cone/3`, inspected without modifying the
  database via `Selecto.Repo.preview/1`, and executed atomically via
  `Selecto.Repo.execute/1`.
  """

  alias Selecto.Repo.{Cone, Session}
  alias Selecto.Repo.Cone.Diff

  @type t :: %__MODULE__{
          cone: Cone.t(),
          session: Session.t(),
          diff: Diff.t(),
          operation: SelectoUpdato.Operation.t() | nil,
          noop?: boolean()
        }

  @enforce_keys [:cone, :session, :diff]
  defstruct [:cone, :session, :diff, :operation, noop?: false]
end
