defmodule Selecto.Repo.Error do
  @moduledoc """
  Structured `Selecto.Error` helpers and HTTP status mappings for `Selecto.Repo`.
  """

  alias Selecto.Error

  @http_status %{
    # 404 Not Found
    repo_record_not_found: 404,

    # 412 Precondition Failed
    stale_revision: 412,

    # 428 Precondition Required
    row_revision_required: 428,

    # 409 Conflict
    cardinality_mismatch: 409,
    repo_multiple_matches: 409,
    repo_duplicate_identity: 409,
    repo_unknown_child_identity: 409,
    repo_child_omitted: 409,

    # 403 Forbidden
    repo_relationship_not_selected: 403,
    repo_relationship_not_writable: 403,
    repo_relationship_delete_forbidden: 403,
    repo_field_not_updatable: 403,
    repo_scope_change_forbidden: 403,
    repo_parent_reassignment_forbidden: 403,
    repo_missing_tenant: 403,
    missing_tenant_scope: 403,
    unauthorized: 403,
    forbidden: 403,

    # 422 Unprocessable Entity
    repo_missing_required_field: 422,
    repo_unknown_field: 422,
    repo_unknown_relationship: 422,
    repo_identity_change: 422,
    repo_identity_mismatch: 422,
    repo_domain_incompatible_root: 422,
    repo_query_not_updatable: 422,
    repo_empty_update: 422,
    invalid_row_revision: 422,
    row_revision_mismatch: 422,
    validation_failed: 422,
    data_rule_failed: 422,
    invalid_value: 422,
    required_data_rule_pending: 422,

    # 400 Bad Request
    repo_invalid_argument: 400,
    repo_invalid_identity: 400,
    repo_invalid_cursor: 400,
    repo_unordered_first: 400,
    repo_unordered_page: 400,
    invalid_query: 400,

    # 500 Internal Server Error: COMMIT got no answer, so the write may have been saved
    transaction_outcome_unknown: 500
  }

  # Selecto gives some codes as strings.
  @http_status_by_name Map.new(@http_status, fn {code, status} ->
                         {Atom.to_string(code), status}
                       end)

  @spec error(atom(), String.t(), map()) :: {:error, Error.t()}
  def error(code, message, details \\ %{}) when is_atom(code) and is_binary(message) do
    {:error, build(code, message, details)}
  end

  @spec build(atom(), String.t(), map()) :: Error.t()
  def build(code, message, details \\ %{}) when is_atom(code) and is_binary(message) do
    Error.new(:validation_error, message, code: code, details: Map.put(details, :code, code))
    |> Error.normalize()
  end

  @spec http_status(Error.t() | term()) :: pos_integer()
  def http_status(%Error{code: code}) when is_atom(code) or is_binary(code),
    do: Map.get(@http_status_by_name, to_string(code), 500)

  def http_status(_other), do: 500

  @spec http_payload(Error.t() | term()) :: map()
  def http_payload(%Error{code: code} = err) do
    # Every other server error is hidden. This one tells the client not to repeat the write.
    if http_status(err) == 500 and code != :transaction_outcome_unknown do
      %{error: %{code: "internal_error", message: "internal server error", details: %{}}}
    else
      %{
        error: %{
          code: to_string(err.code),
          message: err.message,
          details: err.details || %{}
        }
      }
    end
  end

  def http_payload(_other) do
    %{error: %{code: "internal_error", message: "internal server error", details: %{}}}
  end
end
