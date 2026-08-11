defmodule Malleable.FakeAPI do
  @moduledoc """
  Scripted stand-in for Malleable.API. Scripts are keyed by a substring of the
  conversation's FIRST user message, so concurrently-running agents (parent +
  subagents) each pop from their own response queue. Also records the tool
  names offered on every call, for asserting policy filtering.
  """

  @store __MODULE__.Store

  def install(scripts) do
    if pid = Process.whereis(@store), do: Elixir.Agent.stop(pid)
    {:ok, _} = Elixir.Agent.start_link(fn -> %{scripts: scripts, calls: []} end, name: @store)
    :ok
  end

  def calls, do: Elixir.Agent.get(@store, & &1.calls)

  def chat(messages, _system, tools, _opts) do
    first =
      messages
      |> Enum.find(fn m -> m["role"] == "user" and is_binary(m["content"]) end)
      |> Map.fetch!("content")

    tool_names = Enum.map(tools, & &1["name"])

    blocks =
      Elixir.Agent.get_and_update(@store, fn %{scripts: scripts, calls: calls} ->
        {key, _} =
          Enum.find(scripts, fn {k, _} -> String.contains?(first, k) end) ||
            raise "FakeAPI: no script matches first user message #{inspect(first)}"

        case scripts[key] do
          [] ->
            raise "FakeAPI: script #{inspect(key)} exhausted"

          [head | rest] ->
            {head,
             %{scripts: Map.put(scripts, key, rest), calls: calls ++ [{key, tool_names}]}}
        end
      end)

    {:ok, %{"content" => blocks, "stop_reason" => "end_turn"}}
  end

  # --- block builders ---

  def text(t), do: %{"type" => "text", "text" => t}

  def tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
end
