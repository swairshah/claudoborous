defmodule Malleable.ToolRegistry do
  @moduledoc """
  Live registry of tool modules. Static (protected) tools are registered at
  boot; dynamic tools are compiled from source at runtime via `define/4`,
  hot-loaded into the VM, persisted to disk, and reloaded at next boot.

  Each entry carries a capability tag that gates which agents see it:
    :none     — subject only to the policy's allowed_tools list
    :define   — requires policy.can_define_tools
    :spawn    — requires policy.can_spawn
    :subagent — only shown to subagents (e.g. notify_parent)
  """

  use GenServer
  alias Malleable.{Policy, Tool}

  @name __MODULE__

  @static [
    {Malleable.Tools.Read, :none},
    {Malleable.Tools.Write, :none},
    {Malleable.Tools.Edit, :none},
    {Malleable.Tools.Glob, :none},
    {Malleable.Tools.Grep, :none},
    {Malleable.Tools.Bash, :none},
    {Malleable.Tools.ListTools, :none},
    {Malleable.Tools.ToolSource, :none},
    {Malleable.Tools.Introspect, :none},
    {Malleable.Tools.MySource, :none},
    {Malleable.Tools.DefineTool, :define},
    {Malleable.Tools.RemoveTool, :define},
    {Malleable.Tools.RollbackTool, :define},
    {Malleable.Tools.HotReload, :define},
    {Malleable.Tools.SpawnSubagent, :spawn},
    {Malleable.Tools.SendToSubagent, :spawn},
    {Malleable.Tools.AwaitSubagent, :spawn},
    {Malleable.Tools.ListSubagents, :spawn},
    {Malleable.Tools.KillSubagent, :spawn},
    {Malleable.Tools.NotifyParent, :subagent}
  ]

  # --- client ---

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: @name)

  def fetch(name), do: GenServer.call(@name, {:fetch, name})
  def define(name, description, params, code), do: GenServer.call(@name, {:define, name, description, params, code})
  def remove(name), do: GenServer.call(@name, {:remove, name})
  def rollback(name), do: GenServer.call(@name, {:rollback, name})
  def list, do: GenServer.call(@name, :list)
  def source(name), do: GenServer.call(@name, {:source, name})
  def schemas(%Policy{} = policy), do: GenServer.call(@name, {:schemas, policy})
  def allowed?(name, %Policy{} = policy), do: GenServer.call(@name, {:allowed?, name, policy})

  # --- server ---

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :persist_dir)
    File.mkdir_p!(dir)

    tools =
      for {mod, cap} <- @static, into: %{} do
        {mod.name(), %{module: mod, capability: cap, protected: true, manifest: nil, history: []}}
      end

    {:ok, load_persisted(%{tools: tools, dir: dir})}
  end

  @impl true
  def handle_call({:fetch, name}, _from, state) do
    case state.tools[name] do
      nil -> {:reply, :error, state}
      entry -> {:reply, {:ok, entry.module}, state}
    end
  end

  def handle_call({:define, name, description, params, code}, _from, state) do
    case do_define(state, name, description, params, code, persist: true) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, msg} -> {:reply, {:error, msg}, state}
    end
  end

  def handle_call({:remove, name}, _from, state) do
    case state.tools[name] do
      nil ->
        {:reply, {:error, "no tool named '#{name}'"}, state}

      %{protected: true} ->
        {:reply, {:error, "'#{name}' is a protected core tool and cannot be removed"}, state}

      entry ->
        purge_module(entry.module)
        File.rm(manifest_path(state.dir, name))
        {:reply, :ok, %{state | tools: Map.delete(state.tools, name)}}
    end
  end

  def handle_call({:rollback, name}, _from, state) do
    case state.tools[name] do
      nil ->
        {:reply, {:error, "no tool named '#{name}'"}, state}

      %{protected: true} ->
        {:reply, {:error, "'#{name}' is a static tool (edit its source and hot_reload instead)"}, state}

      %{history: []} ->
        {:reply, {:error, "no previous version of '#{name}' to roll back to"}, state}

      %{history: [prev | rest]} = entry ->
        case compile(prev.name, prev.description, prev.params, prev.code) do
          {:ok, mod} ->
            entry = %{entry | module: mod, manifest: prev, history: rest}
            persist(state.dir, prev)
            {:reply, :ok, put_in(state.tools[name], entry)}

          {:error, msg} ->
            {:reply, {:error, "rollback failed to compile: #{msg}"}, state}
        end
    end
  end

  def handle_call(:list, _from, state) do
    entries =
      state.tools
      |> Enum.map(fn {name, e} ->
        %{
          name: name,
          description: e.module.description(),
          protected: e.protected,
          capability: e.capability,
          versions: length(e.history) + 1,
          dynamic: e.manifest != nil
        }
      end)
      |> Enum.sort_by(&{&1.dynamic, &1.name})

    {:reply, entries, state}
  end

  def handle_call({:source, name}, _from, state) do
    reply =
      case state.tools[name] do
        nil ->
          {:error, "no tool named '#{name}'"}

        %{manifest: %{code: code} = m} ->
          {:ok, "# dynamic tool '#{name}' (#{length(state.tools[name].history) + 1} version(s))\n" <>
                  "# params: #{inspect(m.params)}\n#{code}"}

        %{module: mod} ->
          path = mod.module_info(:compile)[:source] |> List.to_string()
          {:ok, "# static tool '#{name}' defined in #{path}\n" <> File.read!(path)}
      end

    {:reply, reply, state}
  end

  def handle_call({:schemas, policy}, _from, state) do
    schemas =
      state.tools
      |> Enum.filter(fn {name, e} -> visible?(name, e, policy) end)
      |> Enum.sort_by(fn {name, _} -> name end)
      |> Enum.map(fn {_, e} -> Tool.to_schema(e.module) end)

    {:reply, schemas, state}
  end

  def handle_call({:allowed?, name, policy}, _from, state) do
    case state.tools[name] do
      nil -> {:reply, false, state}
      entry -> {:reply, visible?(name, entry, policy), state}
    end
  end

  defp visible?(name, entry, policy) do
    case entry.capability do
      :none -> Policy.allows_tool?(policy, name)
      :define -> policy.can_define_tools
      :spawn -> policy.can_spawn
      :subagent -> policy.subagent?
    end
  end

  # --- define / compile ---

  defp do_define(state, name, description, params, code, opts) do
    with :ok <- validate_name(state, name),
         :ok <- validate_params(params),
         {:ok, mod} <- compile(name, description, params, code) do
      manifest = %{name: name, description: description, params: params, code: code}

      entry =
        case state.tools[name] do
          nil -> %{module: mod, capability: :none, protected: false, manifest: manifest, history: []}
          old -> %{old | module: mod, manifest: manifest, history: [old.manifest | old.history]}
        end

      if opts[:persist], do: persist(state.dir, manifest)
      {:ok, put_in(state.tools[name], entry)}
    end
  end

  defp validate_name(state, name) do
    cond do
      not Regex.match?(~r/^[a-z][a-z0-9_]{0,39}$/, name) ->
        {:error, "tool name must match [a-z][a-z0-9_]{0,39}, got #{inspect(name)}"}

      match?(%{protected: true}, state.tools[name]) ->
        {:error, "'#{name}' is a protected core tool and cannot be redefined"}

      true ->
        :ok
    end
  end

  @valid_types ~w(string number boolean list map)

  defp validate_params(params) when is_map(params) do
    bad =
      Enum.reject(params, fn {k, t} ->
        is_binary(k) and is_binary(t) and String.trim_trailing(t, "?") in @valid_types
      end)

    case bad do
      [] -> :ok
      _ -> {:error, "invalid params spec #{inspect(bad)}: types are string|number|boolean|list|map with optional trailing ?"}
    end
  end

  defp validate_params(other), do: {:error, "params must be a map, got #{inspect(other)}"}

  defp dynamic_module(name), do: Module.concat(Malleable.Tools.Dynamic, Macro.camelize(name))

  defp module_source(name, description, params, code) do
    """
    defmodule #{inspect(dynamic_module(name))} do
      @behaviour Malleable.Tool
      def name, do: #{inspect(name)}
      def description, do: #{inspect(description)}
      def params, do: #{inspect(params)}
      def run(args, ctx) do
        handler = (#{code})
        Malleable.Tool.invoke(handler, args, ctx)
      end
    end
    """
  end

  defp compile(name, description, params, code) do
    src = module_source(name, description, params, code)
    prev_opts = Code.compiler_options(ignore_module_conflict: true)

    try do
      compiled = Code.compile_string(src, "dynamic_tool_#{name}.ex")
      mod = dynamic_module(name)

      if Enum.any?(compiled, fn {m, _} -> m == mod end) do
        {:ok, mod}
      else
        {:error, "compilation did not produce module #{inspect(mod)}"}
      end
    rescue
      e -> {:error, "compile error:\n" <> Exception.format(:error, e, [])}
    after
      Code.compiler_options(prev_opts)
    end
  end

  defp purge_module(mod) do
    :code.purge(mod)
    :code.delete(mod)
  end

  # --- persistence ---

  defp manifest_path(dir, name), do: Path.join(dir, name <> ".tool")

  defp persist(dir, manifest) do
    content = """
    # Tool defined at runtime by the agent (define_tool). Loaded at boot.
    %{
      name: #{inspect(manifest.name)},
      description: #{inspect(manifest.description)},
      params: #{inspect(manifest.params)},
      code: #{inspect(manifest.code)}
    }
    """

    File.write!(manifest_path(dir, manifest.name), content)
  end

  defp load_persisted(state) do
    state.dir
    |> Path.join("*.tool")
    |> Path.wildcard()
    |> Enum.reduce(state, fn file, acc ->
      try do
        {%{name: n, description: d, params: p, code: c}, _} = Code.eval_file(file)

        case do_define(acc, n, d, p, c, persist: false) do
          {:ok, acc} -> acc
          {:error, msg} -> (IO.warn("skipping persisted tool #{file}: #{msg}"); acc)
        end
      rescue
        e -> (IO.warn("skipping persisted tool #{file}: #{Exception.message(e)}"); acc)
      end
    end)
  end
end
