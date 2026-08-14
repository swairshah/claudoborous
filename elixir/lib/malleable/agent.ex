defmodule Malleable.Agent do
  @moduledoc """
  An agent as a GenServer. The agentic loop for each task runs in a monitored
  runner process so the GenServer stays responsive to status/await/inject
  while the loop is making API calls and running tools.

  Messages can be injected into a running task (by the parent agent, a tool,
  or a subagent finishing) — the runner drains them between API iterations,
  so steering lands mid-task.
  """

  use GenServer, restart: :temporary
  alias Malleable.{Policy, Tool, ToolRegistry}

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @cyan "\e[36m"
  @green "\e[32m"
  @yellow "\e[33m"

  # --- client API ---

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    parent = Keyword.get(opts, :parent)
    via = {:via, Registry, {Malleable.AgentRegistry, name, %{parent: parent}}}
    GenServer.start_link(__MODULE__, opts, name: via)
  end

  def whereis(name) do
    case Registry.lookup(Malleable.AgentRegistry, name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  def list_all do
    Malleable.AgentRegistry
    |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.map(fn {name, pid, _meta} ->
      case safe_status(pid) do
        nil -> nil
        s -> Map.merge(s, %{name: name, pid: pid})
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.name)
  end

  defp safe_status(pid) do
    try do
      GenServer.call(pid, :status, 2000)
    catch
      :exit, _ -> nil
    end
  end

  def run_task(agent, text), do: GenServer.cast(agent, {:run, text})
  def await(agent, timeout \\ :infinity), do: GenServer.call(agent, :await, timeout)
  def inject(agent, text), do: send(resolve(agent), {:inject, text})
  def status(agent), do: GenServer.call(resolve(agent), :status)
  def clear(agent), do: GenServer.call(resolve(agent), :clear)
  def history(agent), do: GenServer.call(resolve(agent), :history)

  defp resolve(pid) when is_pid(pid), do: pid
  defp resolve(name) when is_binary(name), do: whereis(name)

  # --- server ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       name: Keyword.fetch!(opts, :name),
       policy: Keyword.get(opts, :policy, %Policy{}),
       parent: Keyword.get(opts, :parent),
       api_mod: Keyword.get(opts, :api_mod, Malleable.API),
       messages: [],
       status: :idle,
       runner: nil,
       waiters: [],
       pending: [],
       last_result: nil
     }}
  end

  @impl true
  def handle_cast({:run, text}, state) do
    if state.status == :running do
      {:noreply, %{state | pending: state.pending ++ [text]}}
    else
      {:noreply, start_run(state, [text])}
    end
  end

  @impl true
  def handle_call(:await, from, state) do
    case state.status do
      :running -> {:noreply, %{state | waiters: [from | state.waiters]}}
      _ -> {:reply, {:ok, state.last_result || "(no result yet)"}, state}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{status: state.status, msgs: length(state.messages), root: state.parent == nil}, state}
  end

  def handle_call(:history, _from, state), do: {:reply, state.messages, state}

  def handle_call(:clear, _from, %{status: :idle} = state),
    do: {:reply, :ok, %{state | messages: [], last_result: nil}}

  def handle_call(:clear, _from, state), do: {:reply, {:error, :busy}, state}

  @impl true
  def handle_info({:inject, text}, state) do
    case state do
      %{status: :running, runner: {pid, _ref}} ->
        send(pid, {:inject, text})
        {:noreply, state}

      _ ->
        say(tag(state), "#{@yellow}⏺ queued message (delivered next turn):#{@reset} #{preview(text, 80)}")
        {:noreply, %{state | pending: state.pending ++ [text]}}
    end
  end

  def handle_info({:runner_result, pid, {messages, final}}, %{runner: {pid, ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = finish_run(state, messages, final)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _down_pid, reason}, %{runner: {_runner_pid, ref}} = state) do
    final = "task runner crashed: #{Exception.format_exit(reason)}"
    state = finish_run(state, state.messages, final)
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # kill in-flight runner and any subagents we spawned
    case state.runner do
      {pid, _ref} -> Process.exit(pid, :kill)
      _ -> :ok
    end

    self_pid = self()

    children =
      Malleable.AgentRegistry
      |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$2", :"$3"}}]}])
      |> Enum.filter(fn {_pid, meta} -> meta[:parent] == self_pid end)
      |> Enum.map(fn {pid, _} -> pid end)

    # detach: the supervisor is blocked waiting on OUR shutdown, so calling it
    # synchronously from here would deadlock until the kill timeout
    if children != [] do
      spawn(fn ->
        Enum.each(children, &DynamicSupervisor.terminate_child(Malleable.Subagents, &1))
      end)
    end
  end

  # --- run lifecycle ---

  defp start_run(state, texts) do
    messages = state.messages ++ Enum.map(texts, &%{"role" => "user", "content" => &1})
    server = self()

    ctx = %{
      agent: server,
      agent_name: state.name,
      policy: state.policy,
      parent: state.parent,
      api_mod: state.api_mod
    }

    tag = tag(state)
    api_mod = state.api_mod
    policy = state.policy

    {pid, ref} =
      spawn_monitor(fn ->
        result = loop(messages, ctx, api_mod, policy, tag, 0)
        send(server, {:runner_result, self(), result})
      end)

    %{state | status: :running, runner: {pid, ref}, pending: [], messages: messages}
  end

  defp finish_run(state, messages, final) do
    Enum.each(state.waiters, &GenServer.reply(&1, {:ok, final}))

    if state.waiters == [] and state.parent != nil do
      __MODULE__.inject(state.parent, "[subagent #{state.name} finished]\n#{final}")
    end

    state = %{
      state
      | status: :idle,
        runner: nil,
        waiters: [],
        messages: messages,
        last_result: final
    }

    if state.pending == [], do: state, else: start_run(state, state.pending)
  end

  # --- the agentic loop (runs in the runner process) ---

  defp loop(messages, ctx, api_mod, policy, tag, turn) do
    messages = drain_injects(messages, tag)

    if turn >= policy.max_turns do
      {messages, "(stopped: reached max_turns=#{policy.max_turns})"}
    else
      tools = ToolRegistry.schemas(policy)

      case api_mod.chat(messages, system_prompt(ctx), tools, model: policy.model) do
        {:error, reason} ->
          say(tag, "#{@yellow}⏺ API error:#{@reset} #{reason}")
          {messages, "API error: #{reason}"}

        {:ok, %{"content" => blocks}} ->
          {texts, results} = handle_blocks(blocks, ctx, policy, tag)
          messages = messages ++ [%{"role" => "assistant", "content" => blocks}]

          if results == [] do
            {messages, Enum.join(texts, "\n")}
          else
            messages = messages ++ [%{"role" => "user", "content" => results}]
            loop(messages, ctx, api_mod, policy, tag, turn + 1)
          end
      end
    end
  end

  defp handle_blocks(blocks, ctx, policy, tag) do
    Enum.reduce(blocks, {[], []}, fn block, {texts, results} ->
      case block do
        %{"type" => "text", "text" => text} ->
          say(tag, "\n#{@cyan}⏺#{@reset} #{render_markdown(text)}")
          {texts ++ [text], results}

        %{"type" => "tool_use", "id" => id, "name" => tool_name, "input" => args} ->
          say(tag, "\n#{@green}⏺ #{String.capitalize(tool_name)}#{@reset}(#{@dim}#{arg_preview(args)}#{@reset})")
          result = dispatch_tool(tool_name, args, ctx, policy)
          say(tag, "  #{@dim}⎿  #{preview(result, 60)}#{@reset}")

          {texts,
           results ++ [%{"type" => "tool_result", "tool_use_id" => id, "content" => result}]}

        _ ->
          {texts, results}
      end
    end)
  end

  defp dispatch_tool(tool_name, args, ctx, policy) do
    with {:ok, mod} <- ToolRegistry.fetch(tool_name),
         true <- ToolRegistry.allowed?(tool_name, policy) do
      Tool.execute(mod, args, ctx)
    else
      :error -> "error: unknown tool '#{tool_name}'"
      false -> "error: tool '#{tool_name}' is not permitted by this agent's policy"
    end
  end

  defp drain_injects(messages, tag) do
    receive do
      {:inject, text} ->
        say(tag, "\n#{@yellow}⏺ injected:#{@reset} #{preview(text, 80)}")
        drain_injects(messages ++ [%{"role" => "user", "content" => text}], tag)
    after
      0 -> messages
    end
  end

  # --- system prompt: the agent knows what it is ---

  defp system_prompt(ctx) do
    identity =
      ctx.policy.system_prompt ||
        "You are '#{ctx.agent_name}', a concise coding agent. cwd: #{File.cwd!()}"

    identity <> "\n\n" <> runtime_prompt(ctx)
  end

  defp runtime_prompt(ctx) do
    p = ctx.policy

    [
      """
      ## Your runtime
      You are not a static program: you run as a supervised Elixir GenServer on the BEAM VM \
      (agent process #{inspect(ctx.agent)}, node #{node()}). Your tools are live Elixir modules \
      in a hot-swappable registry, and the tool list you see is rebuilt from that registry on \
      every API call. Tool crashes are isolated: you get the exception and stack trace back as \
      the tool result — read it, fix the code, retry. Use `introspect` to see your process and \
      VM state, and `my_source` to read the source of any of your own modules or tools.\
      """,
      if p.can_define_tools do
        """
        ## Self-modification
        - `define_tool` compiles a new tool from Elixir source into the running VM; it becomes \
        callable on your NEXT turn. Redefining keeps history: `rollback_tool` reverts, \
        `remove_tool` deletes. Tools you define persist to disk and are reloaded at boot, so \
        you accrete capability across sessions. Prefer defining a tool over repeating a \
        multi-step bash pipeline you expect to need again.
        - The core tools (read, write, edit, glob, grep, bash) and meta-tools are protected \
        and cannot be removed or redefined.
        - `hot_reload` recompiles any .ex file into the VM. Combined with read/edit on your \
        own source (via `my_source`), you can modify your own implementation while running.\
        """
      end,
      if p.can_spawn do
        """
        ## Subagents
        `spawn_subagent` starts another agent as a concurrent supervised BEAM process with its \
        own conversation and a capability policy you choose: its toolset, whether it may define \
        tools or spawn subagents (default: it may not), its turn budget, model and system \
        prompt. It works in parallel with you and reports its result back automatically. \
        `send_to_subagent` injects steering mid-task, `await_subagent` blocks for the result, \
        `list_subagents` shows status, `kill_subagent` terminates. Grant each subagent the \
        minimum capabilities its task needs.\
        """
      end,
      if ctx.parent do
        """
        ## You are a subagent
        You were spawned by a parent agent (#{inspect(ctx.parent)}). Your final message for \
        each task is reported to your parent automatically; use `notify_parent` only for \
        important mid-task updates or questions. Messages may be injected into your \
        conversation at any time — treat them as steering. Turn budget: #{p.max_turns}.\
        """
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  # --- output ---

  defp tag(%{parent: nil}), do: nil
  defp tag(%{name: name}), do: name

  defp say(nil, iodata), do: IO.puts(iodata)
  defp say(name, iodata), do: IO.puts([@dim, "[", name, "] ", @reset, iodata])

  defp render_markdown(text),
    do: Regex.replace(~r/\*\*(.+?)\*\*/s, text, @bold <> "\\1" <> @reset)

  defp arg_preview(args) when map_size(args) == 0, do: ""

  defp arg_preview(args) do
    args |> Map.values() |> List.first() |> to_preview_string() |> String.slice(0, 50)
  end

  defp to_preview_string(v) when is_binary(v), do: String.replace(v, "\n", "⏎")
  defp to_preview_string(v), do: inspect(v)

  defp preview(text, width) do
    lines = String.split(text, "\n")
    first = String.slice(hd(lines), 0, width)

    cond do
      length(lines) > 1 -> "#{first} ... +#{length(lines) - 1} lines"
      String.length(hd(lines)) > width -> first <> "..."
      true -> first
    end
  end
end
