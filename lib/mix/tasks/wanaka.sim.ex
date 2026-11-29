defmodule Mix.Tasks.Wanaka.Sim do
  @shortdoc "Starts local simulated REST microservices for testing WanakaBff"
  @moduledoc """
  Starts local simulated REST microservice instances (`auth`, `users`, `orders`)
  on the ports configured in `config/config.exs` so you can exercise WanakaBff
  before connecting real microservices.

      mix wanaka.sim
  """

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:jason)

    nodes = WanakaBff.Simulator.start_configured_cluster()

    Mix.shell().info("WanakaBff Microservice Simulator running:")

    Enum.each(nodes, fn node ->
      Mix.shell().info("  [#{node.service}] #{node.id} -> #{node.base_url}")
    end)

    Mix.shell().info("""

    Start WanakaBff in another terminal:
      mix run --no-halt

    Runtime failure/latency simulation per node:
      curl -X POST http://127.0.0.1:4201/_sim/control -H "content-type: application/json" -d '{"fail_requests": true}'
      curl -X POST http://127.0.0.1:4201/_sim/control -H "content-type: application/json" -d '{"healthy": false}'
      curl -X POST http://127.0.0.1:4201/_sim/control -H "content-type: application/json" -d '{"delay_ms": 250}'
    """)

    Process.sleep(:infinity)
  end
end
