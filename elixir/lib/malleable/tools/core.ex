# The protected core toolset — the static part of the agent that cannot be
# removed at runtime (read/write/edit/glob/grep/bash, straight port of nanocode).

defmodule Malleable.Tools.Read do
  @behaviour Malleable.Tool
  def name, do: "read"
  def description, do: "Read file with line numbers (file path, not directory)"
  def params, do: %{"path" => "string", "offset" => "number?", "limit" => "number?"}

  def run(%{"path" => path} = args, _ctx) do
    lines = path |> File.read!() |> String.split("\n")
    offset = Map.get(args, "offset", 0)
    limit = Map.get(args, "limit", length(lines))

    lines
    |> Enum.drop(offset)
    |> Enum.take(limit)
    |> Enum.with_index(offset + 1)
    |> Enum.map_join("\n", fn {line, n} ->
      String.pad_leading(Integer.to_string(n), 4) <> "| " <> line
    end)
  end
end

defmodule Malleable.Tools.Write do
  @behaviour Malleable.Tool
  def name, do: "write"
  def description, do: "Write content to file (creates parent dirs)"
  def params, do: %{"path" => "string", "content" => "string"}

  def run(%{"path" => path, "content" => content}, _ctx) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    "ok"
  end
end

defmodule Malleable.Tools.Edit do
  @behaviour Malleable.Tool
  def name, do: "edit"
  def description, do: "Replace old with new in file (old must be unique unless all=true)"
  def params, do: %{"path" => "string", "old" => "string", "new" => "string", "all" => "boolean?"}

  def run(%{"path" => path, "old" => old, "new" => new} = args, _ctx) do
    text = File.read!(path)
    all? = Map.get(args, "all", false)

    count = if old == "", do: 0, else: length(String.split(text, old)) - 1

    cond do
      count == 0 ->
        "error: old_string not found"

      count > 1 and not all? ->
        "error: old_string appears #{count} times, must be unique (use all=true)"

      true ->
        replacement =
          if all?, do: String.replace(text, old, new), else: String.replace(text, old, new, global: false)

        File.write!(path, replacement)
        "ok"
    end
  end
end

defmodule Malleable.Tools.Glob do
  @behaviour Malleable.Tool
  def name, do: "glob"
  def description, do: "Find files by pattern, sorted by mtime (e.g. pat=**/*.ex)"
  def params, do: %{"pat" => "string", "path" => "string?"}

  def run(%{"pat" => pat} = args, _ctx) do
    root = Map.get(args, "path", ".")

    files =
      root
      |> Path.join(pat)
      |> Path.wildcard()
      |> Enum.sort_by(&mtime/1, :desc)

    case files do
      [] -> "none"
      _ -> Enum.join(files, "\n")
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular, mtime: m}} -> m
      _ -> 0
    end
  end
end

defmodule Malleable.Tools.Grep do
  @behaviour Malleable.Tool
  def name, do: "grep"
  def description, do: "Search files recursively for regex pattern (max 50 hits)"
  def params, do: %{"pat" => "string", "path" => "string?"}

  def run(%{"pat" => pat} = args, _ctx) do
    case Regex.compile(pat) do
      {:error, reason} ->
        "error: bad regex: #{inspect(reason)}"

      {:ok, re} ->
        root = Map.get(args, "path", ".")

        hits =
          [root, Path.join(root, "**")]
          |> Enum.flat_map(&Path.wildcard/1)
          |> Enum.uniq()
          |> Stream.filter(&File.regular?/1)
          |> Stream.flat_map(&file_hits(&1, re))
          |> Enum.take(50)

        case hits do
          [] -> "none"
          _ -> Enum.join(hits, "\n")
        end
    end
  end

  defp file_hits(path, re) do
    case File.read(path) do
      {:ok, content} ->
        if String.contains?(content, <<0>>) or not String.valid?(content) do
          []
        else
          content
          |> String.split("\n")
          |> Enum.with_index(1)
          |> Enum.filter(fn {line, _} -> Regex.match?(re, line) end)
          |> Enum.map(fn {line, n} -> "#{path}:#{n}:#{String.trim_trailing(line)}" end)
        end

      _ ->
        []
    end
  end
end

defmodule Malleable.Tools.Bash do
  @behaviour Malleable.Tool
  def name, do: "bash"
  def description, do: "Run shell command (default timeout 30s, override with timeout param)"
  def params, do: %{"cmd" => "string", "timeout" => "number?"}

  def run(%{"cmd" => cmd} = args, _ctx) do
    seconds = Map.get(args, "timeout", 30)

    {argv, timed?} =
      if System.find_executable("timeout") do
        {["timeout", Integer.to_string(seconds), "bash", "-c", cmd], true}
      else
        {["bash", "-c", cmd], false}
      end

    [exe | rest] = argv
    {out, code} = System.cmd(exe, rest, stderr_to_stdout: true)
    out = String.trim(out)

    cond do
      timed? and code == 124 -> out <> "\n(timed out after #{seconds}s)"
      code != 0 -> (if out == "", do: "(empty)", else: out) <> "\n(exit #{code})"
      out == "" -> "(empty)"
      true -> out
    end
  end
end
