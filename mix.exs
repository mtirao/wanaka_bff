defmodule WanakaBff.MixProject do
  use Mix.Project

  def project do
    [
      app: :wanaka_bff,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {WanakaBff.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:finch, "~> 0.19"},
      {:jason, "~> 1.4"}
    ]
  end
end
