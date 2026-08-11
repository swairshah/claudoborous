# malleable — a self-modifying nanocode on the BEAM

An Elixir port of `nanocode.py` with a twist: the agent runs as a supervised
GenServer on the BEAM VM, **knows that it does** (it's in its system prompt),
and can reshape itself at runtime — add and remove its own tools with hot code
reloading, edit and hot-swap its own implementation, and spawn subagents as
concurrent Elixir processes with capability policies it configures.

Zero dependencies: stdlib + OTP only (own JSON codec, `:httpc` for the API).

## Run

```sh
export ANTHROPIC_API_KEY=sk-...
cd elixir
./run.sh            # or: mix run -e "Malleable.CLI.main()"
```

Commands: `/q` quit, `/c` clear conversation, `/tools`, `/agents`.
`MALLEABLE_MODEL` overrides the model (default `claude-opus-4-5`).

```sh
mix test            # 15 tests, no network needed (scripted fake API)
```

## What makes it malleable

**Hot-loadable tools.** Every tool is a module implementing the
`Malleable.Tool` behaviour, held in a live registry (`ToolRegistry`). The tool
schema sent to the API is rebuilt from the registry on every call, so a tool
the agent defines in turn N is callable in turn N+1 — no restart. The static
core (`read`, `write`, `edit`, `glob`, `grep`, `bash`) is protected and can't
be removed or redefined.

- `define_tool` — agent passes name/description/params/`fn args -> ... end`
  source; it's compiled with `Code.compile_string` and hot-loaded into the VM.
  Redefinition keeps version history.
- `remove_tool` / `rollback_tool` — dynamic tools only.
- Runtime crashes in tool code are contained: the agent gets the exception
  and stack trace back as the tool result, so it can debug its own tools.
- Dynamic tools persist to `tools/*.tool` and reload at boot — the agent
  accretes capability across sessions.

**Self-editing.** `my_source` returns the source of any of the agent's own
modules; `hot_reload` recompiles an `.ex` file into the running VM. So
`my_source` → `edit` → `hot_reload` lets the agent modify its own agentic
loop while it's running (BEAM keeps old code loaded until the next
fully-qualified call — a broken reload reports the compile error and keeps
the old code).

**Subagents as processes.** `spawn_subagent` starts another `Malleable.Agent`
GenServer under a `DynamicSupervisor`, running its task concurrently. The
parent sets a capability policy at spawn time — which tools the child sees,
whether it may define tools or spawn its own subagents (both default *deny*),
turn budget, model, system prompt — and a child can never hold a capability
its parent lacks (`Policy.child/2` intersects grants). Subagents report their
final result to the parent automatically; `send_to_subagent` injects steering
messages *mid-task* (the loop drains its mailbox between API iterations),
`await_subagent` blocks for a result, `kill_subagent` terminates (cascading
to grandchildren).

**Introspection.** `introspect` shows the agent its own process info
(mailbox, memory, reductions), all live agents, and VM stats — the system
prompt tells it it's a BEAM process, so it knows to look.

## Layout

```
lib/malleable/
  agent.ex           # Agent GenServer + agentic loop (runs in a monitored runner proc)
  tool_registry.ex   # live tool registry: compile, hot-load, version, persist
  tool.ex            # tool behaviour + schema builder + crash-containing executor
  policy.ex          # capability policy, intersected down the agent tree
  api.ex             # Anthropic Messages API over :httpc
  json.ex            # minimal JSON codec (Elixir 1.14 has no built-in JSON)
  cli.ex             # REPL driving the root agent
  tools/core.ex      # protected: read write edit glob grep bash
  tools/meta.ex      # define_tool remove_tool rollback_tool list_tools tool_source hot_reload
  tools/subagents.ex # spawn/send/await/list/kill + notify_parent
  tools/introspect.ex# introspect, my_source
```

## Try asking it

- *"Define a tool that counts lines of Elixir code per file in this project,
  then use it."* — watch it `define_tool`, then call the new tool next turn.
- *"Spawn two subagents to summarize `lib/` and `test/` in parallel with
  read-only tools, then combine their reports."*
- *"Read your own agentic loop, add a turn counter to the output, and
  hot-reload yourself."*
- *"Introspect. How many processes is the VM running?"*

## Trust model

Same as nanocode's `bash` tool: the agent already runs arbitrary shell
commands, so `define_tool`/`hot_reload` executing arbitrary Elixir in-VM adds
convenience, not new privilege. Don't point it at anything you wouldn't point
nanocode at.
