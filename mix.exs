defmodule SelectoRepo.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/seeken/selecto_repo"

  def project do
    [
      app: :selecto_repo,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Selecto.Repo",
      description:
        "Domain-governed repository, read-only shaped rows, and editable cones for Selecto",
      source_url: @source_url
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp deps do
    [
      ecosystem_dep(:selecto, "selecto"),
      ecosystem_dep(:selecto_db_postgresql, "selecto_db_postgresql", only: [:dev, :test]),
      ecosystem_dep(:selecto_db_sqlite, "selecto_db_sqlite", only: [:dev, :test]),
      {:stream_data, "~> 1.1", only: [:dev, :test]}
    ]
  end

  defp ecosystem_dep(app, dir_name, opts \\ []) do
    local_path = Path.expand("../#{dir_name}", __DIR__)

    if File.dir?(local_path) do
      {app, Keyword.merge([path: local_path, override: true], opts)}
    else
      {app,
       Keyword.merge([git: "https://github.com/seeken/#{dir_name}.git", branch: "main"], opts)}
    end
  end
end
