# Subagent tools: spawning, steering, awaiting and killing other agent processes.

defmodule Malleable.Tools.SpawnSubagent do
  @behaviour Malleable.Tool
  alias Malleable.Policy

  def name, do: "spawn_subagent"

  def description do
    "Spawn a subagent as a concurrent supervised BEAM process with its own conversation and " <>
      "capability policy. It starts working on `task` immediately, in parallel with you, and " <>
      "reports its final result back to you when done. You choose what it gets: `tools` " <>
      "restricts its toolset (default: same as yours), `can_define_tools` lets it modify tools " <>
      "(default false), `can_spawn_subagents` lets it spawn its own (default false), `max_turns` " <>
      "caps its API round-trips (default 30), `system_prompt` and `model` override defaults. " <>
      "A subagent can never hold a capability you lack."
  end

  def params do
    %{
      "name" => "string",
      "task" => "string",
      "tools" => "list?",
      "can_define_tools" => "boolean?",
      "can_spawn_subagents" => "boolean?",
      "max_turns" => "number?",
      "system_prompt" => "string?",
      "model" => "string?"
    }
  end

  def run(%{"name" => name, "task" => task} = args, ctx) do
    policy = ctx.policy

    cond do
      not policy.can_spawn ->
        "error: this agent is not permitted to spawn subagents"

      policy.max_depth <= 0 ->
        "error: maximum subagent depth reached"

      not Regex.match?(~r/^[a-z][a-z0-9_-]{0,39}$/, name) ->
        "error: subagent name must match [a-z][a-z0-9_-]{0,39}"

      Malleable.Agent.whereis(name) != nil ->
        "error: an agent named '#{name}' already exists"

      true ->
        child_policy = Policy.child(policy, args)

        spec =
          {Malleable.Agent,
           name: name, policy: child_policy, parent: ctx.agent, api_mod: ctx.api_mod}

        case DynamicSupervisor.start_child(Malleable.Subagents, spec) do
          {:ok, pid} ->
            Malleable.Agent.run_task(pid, task)

            "spawned subagent '#{name}' (#{inspect(pid)}); it is working concurrently and will " <>
              "report back when done. Use await_subagent to block for its result, " <>
              "send_to_subagent to steer it, list_subagents to check status."

          {:error, reason} ->
            "error: failed to spawn: #{inspect(reason)}"
        end
    end
  end
end

defmodule Malleable.Tools.SendToSubagent do
  @behaviour Malleable.Tool

  def name, do: "send_to_subagent"

  def description do
    "Send a message to a subagent. If it is mid-task the message is injected into its " <>
      "conversation as steering; if it is idle this starts a new task."
  end

  def params, do: %{"name" => "string", "message" => "string"}

  def run(%{"name" => name, "message" => message}, ctx) do
    case Malleable.Agent.whereis(name) do
      nil ->
        "error: no agent named '#{name}'"

      pid when pid == ctx.agent ->
        "error: '#{name}' is you"

      pid ->
        case Malleable.Agent.status(pid) do
          %{status: :running} ->
            Malleable.Agent.inject(pid, message)
            "message injected into running subagent '#{name}'"

          _ ->
            Malleable.Agent.run_task(pid, message)
            "subagent '#{name}' was idle; started a new task with your message"
        end
    end
  end
end

defmodule Malleable.Tools.AwaitSubagent do
  @behaviour Malleable.Tool

  def name, do: "await_subagent"

  def description do
    "Block until a subagent finishes its current task and return its result " <>
      "(timeout in seconds, default 120). If it times out the subagent keeps running — " <>
      "await again, steer it, or kill it."
  end

  def params, do: %{"name" => "string", "timeout" => "number?"}

  def run(%{"name" => name} = args, ctx) do
    timeout = Map.get(args, "timeout", 120)

    case Malleable.Agent.whereis(name) do
      nil ->
        "error: no agent named '#{name}'"

      pid when pid == ctx.agent ->
        "error: cannot await yourself"

      pid ->
        try do
          {:ok, result} = GenServer.call(pid, :await, timeout * 1000)
          "subagent '#{name}' finished:\n#{result}"
        catch
          :exit, _ ->
            "subagent '#{name}' still running after #{timeout}s (await again, send_to_subagent, or kill_subagent)"
        end
    end
  end
end

defmodule Malleable.Tools.ListSubagents do
  @behaviour Malleable.Tool

  def name, do: "list_subagents"
  def description, do: "List all live agent processes with status, turns used and message count"
  def params, do: %{}

  def run(_args, _ctx) do
    case Malleable.Agent.list_all() do
      [] ->
        "no agents alive"

      agents ->
        Enum.map_join(agents, "\n", fn a ->
          "#{a.name} #{inspect(a.pid)} — #{a.status}, #{a.msgs} messages in history" <>
            if(a.root, do: " (root)", else: "")
        end)
    end
  end
end

defmodule Malleable.Tools.KillSubagent do
  @behaviour Malleable.Tool

  def name, do: "kill_subagent"
  def description, do: "Terminate a subagent process (and its in-flight work) immediately"
  def params, do: %{"name" => "string"}

  def run(%{"name" => name}, ctx) do
    case Malleable.Agent.whereis(name) do
      nil ->
        "error: no agent named '#{name}'"

      pid when pid == ctx.agent ->
        "error: refusing to kill yourself"

      pid ->
        case Malleable.Agent.status(pid) do
          %{root: true} ->
            "error: refusing to kill the root agent"

          _ ->
            DynamicSupervisor.terminate_child(Malleable.Subagents, pid)
            "subagent '#{name}' terminated"
        end
    end
  end
end

defmodule Malleable.Tools.NotifyParent do
  @behaviour Malleable.Tool

  def name, do: "notify_parent"

  def description do
    "Send a mid-task update to your parent agent (your final result is reported automatically; " <>
      "use this only for important progress updates or questions)"
  end

  def params, do: %{"message" => "string"}

  def run(%{"message" => message}, ctx) do
    case ctx.parent do
      nil ->
        "error: you are the root agent, you have no parent"

      parent ->
        Malleable.Agent.inject(parent, "[update from subagent #{ctx.agent_name}]\n#{message}")
        "update sent to parent"
    end
  end
end
