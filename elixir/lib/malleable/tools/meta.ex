# Meta-tools: the agent reshaping its own toolset at runtime.

defmodule Malleable.Tools.DefineTool do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "define_tool"

  def description do
    "Define (or redefine) a tool at runtime. `code` is Elixir source for an anonymous " <>
      "function `fn args -> ... end` (arity 1, or arity 2 to also receive ctx) returning a string; " <>
      "args is a map with string keys. `params` maps param names to types " <>
      "string|number|boolean|list|map, trailing ? = optional (e.g. {\"path\": \"string\", \"limit\": \"number?\"}). " <>
      "The tool is compiled and hot-loaded into the running VM and becomes callable on your NEXT turn. " <>
      "Redefinition keeps history (see rollback_tool). Persists across restarts."
  end

  def params do
    %{"name" => "string", "description" => "string", "params" => "map", "code" => "string"}
  end

  def run(%{"name" => name, "description" => desc, "params" => params, "code" => code}, ctx) do
    cond do
      not ctx.policy.can_define_tools ->
        "error: this agent is not permitted to define tools"

      true ->
        case ToolRegistry.define(name, desc, params, code) do
          :ok -> "tool '#{name}' compiled and hot-loaded; it is callable starting on your next turn"
          {:error, msg} -> "error: #{msg}"
        end
    end
  end
end

defmodule Malleable.Tools.RemoveTool do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "remove_tool"
  def description, do: "Remove a dynamic tool from the registry (core tools are protected)"
  def params, do: %{"name" => "string"}

  def run(%{"name" => name}, ctx) do
    cond do
      not ctx.policy.can_define_tools ->
        "error: this agent is not permitted to modify tools"

      true ->
        case ToolRegistry.remove(name) do
          :ok -> "tool '#{name}' removed and purged from the VM"
          {:error, msg} -> "error: #{msg}"
        end
    end
  end
end

defmodule Malleable.Tools.RollbackTool do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "rollback_tool"
  def description, do: "Revert a dynamic tool to its previous version"
  def params, do: %{"name" => "string"}

  def run(%{"name" => name}, ctx) do
    cond do
      not ctx.policy.can_define_tools ->
        "error: this agent is not permitted to modify tools"

      true ->
        case ToolRegistry.rollback(name) do
          :ok -> "tool '#{name}' rolled back to its previous version"
          {:error, msg} -> "error: #{msg}"
        end
    end
  end
end

defmodule Malleable.Tools.ListTools do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "list_tools"
  def description, do: "List all registered tools with kind and version count"
  def params, do: %{}

  def run(_args, _ctx) do
    ToolRegistry.list()
    |> Enum.map_join("\n", fn t ->
      kind = if t.dynamic, do: "dynamic v#{t.versions}", else: "core/#{t.capability}"
      "#{t.name} [#{kind}] — #{t.description}"
    end)
  end
end

defmodule Malleable.Tools.ToolSource do
  @behaviour Malleable.Tool
  alias Malleable.ToolRegistry

  def name, do: "tool_source"
  def description, do: "Show the source code of a tool (dynamic tools show their fn; static tools show their module file)"
  def params, do: %{"name" => "string"}

  def run(%{"name" => name}, _ctx) do
    case ToolRegistry.source(name) do
      {:ok, src} -> src
      {:error, msg} -> "error: #{msg}"
    end
  end
end

defmodule Malleable.Tools.HotReload do
  @behaviour Malleable.Tool

  def name, do: "hot_reload"

  def description do
    "Recompile an Elixir source file into the running VM (hot code swap). Use with read/edit " <>
      "on your own source files (see my_source) to modify your own implementation at runtime — " <>
      "e.g. edit lib/malleable/agent.ex and hot_reload it. Running processes pick up the new " <>
      "code on their next fully-qualified call. Compile errors are returned; the old code stays loaded."
  end

  def params, do: %{"path" => "string"}

  def run(%{"path" => path}, ctx) do
    cond do
      not ctx.policy.can_define_tools ->
        "error: this agent is not permitted to modify its code"

      not File.exists?(path) ->
        "error: no such file #{path}"

      true ->
        prev = Code.compiler_options(ignore_module_conflict: true)

        try do
          mods = path |> Code.compile_file() |> Enum.map(fn {m, _} -> inspect(m) end)
          "hot-reloaded #{path} — replaced modules: #{Enum.join(mods, ", ")}"
        rescue
          e -> "error: compile failed (old code still loaded):\n" <> Exception.format(:error, e, [])
        after
          Code.compiler_options(prev)
        end
    end
  end
end
