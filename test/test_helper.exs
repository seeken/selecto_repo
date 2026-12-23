ExUnit.start(exclude: [:postgres])

# Tests that need a server refuse to start without one that the environment names.
if Enum.any?(ExUnit.configuration()[:include], &(&1 == :postgres or match?({:postgres, _}, &1))),
  do: SelectoDBPostgreSQL.Verification.ConnectionOptions.options()
