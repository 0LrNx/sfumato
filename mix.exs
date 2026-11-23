defmodule Sfumato.MixProject do
  use Mix.Project

  def project do
    [
      app: :sfumato,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # Fixtures de test (dépôts git jetables) compilées en test seulement.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_ratatui, "~> 0.21"},
      {:req, "~> 0.5"},
      {:jason, "~> 1.4"}
    ]
  end
end
