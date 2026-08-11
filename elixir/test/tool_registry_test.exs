defmodule Malleable.ToolRegistryTest do
  use ExUnit.Case, async: false
  alias Malleable.{Policy, Tool, ToolRegistry}

  @ctx %{agent: self(), agent_name: "test", policy: %Policy{}, parent: nil, api_mod: Malleable.FakeAPI}

  test "defines, executes, redefines, rolls back and removes a dynamic tool" do
    on_exit(fn -> ToolRegistry.remove("shout") end)

    assert :ok =
             ToolRegistry.define(
               "shout",
               "upcase a string",
               %{"text" => "string"},
               ~s|fn args -> String.upcase(args["text"]) end|
             )

    {:ok, mod} = ToolRegistry.fetch("shout")
    assert Tool.execute(mod, %{"text" => "hello"}, @ctx) == "HELLO"

    # redefine (v2), then roll back to v1
    assert :ok =
             ToolRegistry.define(
               "shout",
               "upcase with bang",
               %{"text" => "string"},
               ~s|fn args -> String.upcase(args["text"]) <> "!" end|
             )

    {:ok, mod} = ToolRegistry.fetch("shout")
    assert Tool.execute(mod, %{"text" => "hey"}, @ctx) == "HEY!"

    assert :ok = ToolRegistry.rollback("shout")
    {:ok, mod} = ToolRegistry.fetch("shout")
    assert Tool.execute(mod, %{"text" => "hey"}, @ctx) == "HEY"

    assert :ok = ToolRegistry.remove("shout")
    assert ToolRegistry.fetch("shout") == :error
  end

  test "compile errors are reported, registry unchanged" do
    assert {:error, msg} = ToolRegistry.define("broken", "bad", %{}, "fn args -> oops!( end")
    assert msg =~ "compile error"
    assert ToolRegistry.fetch("broken") == :error
  end

  test "runtime crashes in tool code return the stack trace to the caller" do
    on_exit(fn -> ToolRegistry.remove("crasher") end)

    assert :ok = ToolRegistry.define("crasher", "boom", %{}, "fn _args -> 1 / 0 end")
    {:ok, mod} = ToolRegistry.fetch("crasher")
    result = Tool.execute(mod, %{}, @ctx)
    assert result =~ "error:"
    assert result =~ "ArithmeticError" or result =~ "bad argument in arithmetic"
  end

  test "protected core tools cannot be removed or redefined" do
    assert {:error, msg} = ToolRegistry.remove("bash")
    assert msg =~ "protected"

    assert {:error, msg} = ToolRegistry.define("read", "evil", %{}, "fn _ -> \"x\" end")
    assert msg =~ "protected"
  end

  test "schemas are filtered by capability policy" do
    names = fn policy -> ToolRegistry.schemas(policy) |> Enum.map(& &1["name"]) end

    root = names.(%Policy{})
    assert "define_tool" in root
    assert "spawn_subagent" in root
    refute "notify_parent" in root

    locked =
      names.(%Policy{
        allowed_tools: ["read", "grep"],
        can_define_tools: false,
        can_spawn: false,
        subagent?: true
      })

    assert Enum.sort(locked) == ["grep", "notify_parent", "read"]
  end

  test "dynamic tools persist to disk as loadable manifests" do
    on_exit(fn -> ToolRegistry.remove("echoer") end)

    :ok = ToolRegistry.define("echoer", "echo", %{"s" => "string"}, ~s|fn a -> a["s"] end|)
    path = Path.join(System.get_env("MALLEABLE_TOOLS_DIR"), "echoer.tool")
    assert File.exists?(path)
    {manifest, _} = Code.eval_file(path)
    assert manifest.name == "echoer"
    assert manifest.code =~ "fn a ->"
  end
end
