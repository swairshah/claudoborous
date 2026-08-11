defmodule Malleable.Policy do
  @moduledoc """
  Capability policy for an agent process. The root agent gets everything;
  subagents get whatever their parent grants, and can never hold a capability
  their parent lacks (grants intersect down the tree).
  """

  defstruct allowed_tools: :all,
            # may use define_tool / remove_tool / rollback_tool / hot_reload
            can_define_tools: true,
            # may spawn subagents of its own
            can_spawn: true,
            # remaining spawn depth below this agent
            max_depth: 3,
            # max API round-trips per task
            max_turns: 50,
            # model override (nil = default)
            model: nil,
            # custom system prompt (nil = default identity)
            system_prompt: nil,
            # set for spawned subagents
            subagent?: false

  @type t :: %__MODULE__{}

  def allows_tool?(%__MODULE__{allowed_tools: :all}, _name), do: true
  def allows_tool?(%__MODULE__{allowed_tools: list}, name), do: name in list

  @doc """
  Build a child policy from a parent policy and the spawn_subagent args.
  Capabilities are opt-in (default deny) and always intersected with the
  parent's own capabilities.
  """
  def child(%__MODULE__{} = parent, args) when is_map(args) do
    %__MODULE__{
      allowed_tools: child_tools(parent.allowed_tools, args["tools"]),
      can_define_tools: Map.get(args, "can_define_tools", false) && parent.can_define_tools,
      can_spawn: Map.get(args, "can_spawn_subagents", false) && parent.can_spawn && parent.max_depth > 1,
      max_depth: parent.max_depth - 1,
      max_turns: min(Map.get(args, "max_turns", 30), parent.max_turns),
      model: args["model"] || parent.model,
      system_prompt: args["system_prompt"],
      subagent?: true
    }
  end

  defp child_tools(parent_allowed, nil), do: parent_allowed
  defp child_tools(:all, requested) when is_list(requested), do: requested

  defp child_tools(parent_list, requested) when is_list(requested),
    do: Enum.filter(requested, &(&1 in parent_list))
end
