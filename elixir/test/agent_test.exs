defmodule Malleable.AgentTest do
  use ExUnit.Case, async: false
  alias Malleable.{FakeAPI, Policy, ToolRegistry}
  alias Malleable.Agent, as: MAgent

  defp start_agent(name, opts \\ []) do
    {:ok, pid} =
      DynamicSupervisor.start_child(
        Malleable.Subagents,
        {MAgent,
         name: name,
         policy: Keyword.get(opts, :policy, %Policy{}),
         parent: Keyword.get(opts, :parent),
         api_mod: FakeAPI}
      )

    on_exit(fn ->
      if Process.alive?(pid), do: DynamicSupervisor.terminate_child(Malleable.Subagents, pid)
    end)

    pid
  end

  test "agent hot-defines a tool and calls it on the next turn" do
    on_exit(fn -> ToolRegistry.remove("adder") end)

    FakeAPI.install(%{
      "compute-task" => [
        [
          FakeAPI.text("defining an adder tool"),
          FakeAPI.tool_use("t1", "define_tool", %{
            "name" => "adder",
            "description" => "add two integers",
            "params" => %{"a" => "number", "b" => "number"},
            "code" => ~s|fn args -> Integer.to_string(args["a"] + args["b"]) end|
          })
        ],
        [FakeAPI.tool_use("t2", "adder", %{"a" => 2, "b" => 40})],
        [FakeAPI.text("the answer is 42")]
      ]
    })

    pid = start_agent("t_root")
    MAgent.run_task(pid, "compute-task please")
    assert {:ok, "the answer is 42"} = MAgent.await(pid, 10_000)

    # the hot-loaded tool is live in the registry and its result made it into history
    assert {:ok, _mod} = ToolRegistry.fetch("adder")

    tool_results =
      for %{"role" => "user", "content" => blocks} when is_list(blocks) <- MAgent.history(pid),
          %{"type" => "tool_result", "content" => c} <- blocks,
          do: c

    assert "42" in tool_results
    assert Enum.any?(tool_results, &(&1 =~ "callable starting on your next turn"))
  end

  test "spawns a policy-restricted subagent, collects its result, and the child sees a filtered toolset" do
    FakeAPI.install(%{
      "parent-task" => [
        [
          FakeAPI.tool_use("s1", "spawn_subagent", %{
            "name" => "helper1",
            "task" => "child-task go",
            "tools" => ["read", "grep"]
          })
        ],
        [FakeAPI.tool_use("s2", "await_subagent", %{"name" => "helper1", "timeout" => 10})],
        [FakeAPI.text("parent finished")]
      ],
      "child-task" => [[FakeAPI.text("child result 999")]]
    })

    pid = start_agent("t_parent")

    on_exit(fn ->
      if child = MAgent.whereis("helper1"),
        do: DynamicSupervisor.terminate_child(Malleable.Subagents, child)
    end)

    MAgent.run_task(pid, "parent-task now")
    assert {:ok, "parent finished"} = MAgent.await(pid, 10_000)

    # child's result flowed back into the parent's history via await_subagent
    assert MAgent.history(pid)
           |> inspect()
           |> String.contains?("child result 999")

    # the child was offered exactly its granted tools (+ notify_parent as a subagent)
    {_, child_tools} = Enum.find(FakeAPI.calls(), fn {key, _} -> key == "child-task" end)
    assert Enum.sort(child_tools) == ["grep", "notify_parent", "read"]
    refute "define_tool" in child_tools
    refute "spawn_subagent" in child_tools
  end

  test "injected messages land in a running conversation" do
    FakeAPI.install(%{
      "slow-task" => [
        [FakeAPI.tool_use("b1", "bash", %{"cmd" => "sleep 1"})],
        [FakeAPI.text("done after injection")]
      ]
    })

    pid = start_agent("t_inject")
    MAgent.run_task(pid, "slow-task start")
    Process.sleep(200)
    MAgent.inject(pid, "steering: hurry up")
    assert {:ok, "done after injection"} = MAgent.await(pid, 10_000)

    user_texts =
      for %{"role" => "user", "content" => c} when is_binary(c) <- MAgent.history(pid), do: c

    assert Enum.any?(user_texts, &(&1 =~ "steering: hurry up"))
  end

  test "max_turns bounds the loop" do
    endless = [FakeAPI.tool_use("x", "bash", %{"cmd" => "true"})]
    FakeAPI.install(%{"loop-task" => List.duplicate(endless, 10)})

    pid = start_agent("t_turns", policy: %Policy{max_turns: 3})
    MAgent.run_task(pid, "loop-task forever")
    assert {:ok, result} = MAgent.await(pid, 10_000)
    assert result =~ "max_turns=3"
  end
end
