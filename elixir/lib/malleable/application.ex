defmodule Malleable.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: Malleable.AgentRegistry},
      {Malleable.ToolRegistry, persist_dir: tools_dir()},
      {DynamicSupervisor, name: Malleable.Subagents, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Malleable.Supervisor)
  end

  def tools_dir do
    System.get_env("MALLEABLE_TOOLS_DIR") || Path.expand("tools")
  end
end
