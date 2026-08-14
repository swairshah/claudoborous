# Introspection tools: the agent looking at its own runtime and source.

defmodule Malleable.Tools.Introspect do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "introspect"
  def description, do: "Inspect your own BEAM process, live agents, tool registry and VM stats"
  def params, do: %{}

  def run(_args, ctx) do
    info = Process.info(ctx.agent, [:message_queue_len, :memory, :reductions, :status]) || []
    mem = :erlang.memory()
    {uptime_ms, _} = :erlang.statistics(:wall_clock)
    tools = ToolRegistry.list()
    dynamic = Enum.count(tools, & &1.dynamic)

    agents =
      Malleable.Agent.list_all()
      |> Enum.map_join("\n", fn a ->
        "  #{a.name} #{inspect(a.pid)} — #{a.status}#{if a.root, do: " (root)", else: ""}"
      end)

    """
    agent: #{ctx.agent_name} (GenServer #{inspect(ctx.agent)}, node #{node()})
      mailbox: #{info[:message_queue_len]} pending, memory: #{info[:memory]} bytes, reductions: #{info[:reductions]}
    policy: can_define_tools=#{ctx.policy.can_define_tools} can_spawn=#{ctx.policy.can_spawn} max_depth=#{ctx.policy.max_depth} max_turns=#{ctx.policy.max_turns}
    tools: #{length(tools)} registered (#{dynamic} defined at runtime)
    live agents:
    #{agents}
    vm: #{:erlang.system_info(:process_count)} processes, #{:erlang.system_info(:schedulers_online)} schedulers, uptime #{div(uptime_ms, 1000)}s
    memory: total #{div(mem[:total], 1024 * 1024)}MB, processes #{div(mem[:processes], 1024 * 1024)}MB
    """
  end
end

defmodule Malleable.Tools.MySource do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "my_source"

  def description do
    "Read the source of your own implementation. Target is a module name " <>
      "(e.g. Malleable.Agent, Malleable.ToolRegistry) or a tool name. Combine with " <>
      "edit + hot_reload to modify yourself at runtime."
  end

  def params, do: %{"target" => "string"}

  def run(%{"target" => target}, _ctx) do
    with :error <- tool_source(target),
         :error <- module_source(target) do
      "error: '#{target}' is neither a registered tool nor a loaded module. " <>
        "Loaded Malleable modules: #{loaded_modules()}"
    end
  end

  defp tool_source(target) do
    case ToolRegistry.source(target) do
      {:ok, src} -> src
      {:error, _} -> :error
    end
  end

  defp module_source(target) do
    mod = Module.concat([target])

    with true <- Code.ensure_loaded?(mod),
         source when is_list(source) <- mod.module_info(:compile)[:source],
         {:ok, content} <- File.read(List.to_string(source)) do
      "# #{inspect(mod)} — #{List.to_string(source)}\n" <> content
    else
      _ -> :error
    end
  end

  defp loaded_modules do
    :code.all_loaded()
    |> Enum.map(fn {m, _} -> inspect(m) end)
    |> Enum.filter(&String.starts_with?(&1, "Malleable"))
    |> Enum.sort()
    |> Enum.join(", ")
  end
end
