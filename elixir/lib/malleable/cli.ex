defmodule Malleable.CLI do
  @moduledoc "Interactive REPL driving the root agent (nanocode-style)."

  alias Malleable.{Policy, ToolRegistry}

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @blue "\e[34m"
  @green "\e[32m"

  def main do
    {:ok, _} = Application.ensure_all_started(:malleable)

    {:ok, root} =
      DynamicSupervisor.start_child(
        Malleable.Subagents,
        {Malleable.Agent, name: "root", policy: %Policy{}, parent: nil}
      )

    tool_count = length(ToolRegistry.list())

    IO.puts(
      "#{@bold}malleable#{@reset} | #{@dim}#{Malleable.API.default_model()} | #{File.cwd!()} | " <>
        "#{tool_count} tools | pid #{inspect(root)}#{@reset}"
    )

    IO.puts("#{@dim}commands: /q quit, /c clear, /tools, /agents#{@reset}\n")
    loop(root)
  end

  defp loop(root) do
    IO.puts(separator())
    input = IO.gets("#{@bold}#{@blue}❯#{@reset} ")

    case input do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        case String.trim(line) do
          "" ->
            loop(root)

          cmd when cmd in ["/q", "exit"] ->
            :ok

          "/c" ->
            Malleable.Agent.clear(root)
            IO.puts("#{@green}⏺ Cleared conversation#{@reset}")
            loop(root)

          "/tools" ->
            ToolRegistry.list()
            |> Enum.each(fn t ->
              kind = if t.dynamic, do: "dynamic v#{t.versions}", else: "core"
              IO.puts("#{@bold}#{t.name}#{@reset} #{@dim}[#{kind}] #{t.description}#{@reset}")
            end)

            loop(root)

          "/agents" ->
            Malleable.Agent.list_all()
            |> Enum.each(fn a ->
              IO.puts(
                "#{@bold}#{a.name}#{@reset} #{@dim}#{inspect(a.pid)} #{a.status}, " <>
                  "#{a.msgs} messages#{if a.root, do: " (root)", else: ""}#{@reset}"
              )
            end)

            loop(root)

          text ->
            IO.puts(separator())
            Malleable.Agent.run_task(root, text)
            {:ok, _final} = Malleable.Agent.await(root, :infinity)
            IO.puts("")
            loop(root)
        end
    end
  end

  defp separator do
    width =
      case :io.columns() do
        {:ok, cols} -> min(cols, 80)
        _ -> 80
      end

    @dim <> String.duplicate("─", width) <> @reset
  end
end
