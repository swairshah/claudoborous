defmodule Malleable.JSONTest do
  use ExUnit.Case, async: true
  alias Malleable.JSON

  test "roundtrips nested structures" do
    value = %{
      "model" => "claude-opus-4-5",
      "count" => 42,
      "pi" => 3.14,
      "ok" => true,
      "none" => nil,
      "list" => [1, "two", %{"three" => 3}],
      "text" => "line1\nline2\t\"quoted\" \\ backslash"
    }

    assert value |> JSON.encode!() |> JSON.decode!() == value
  end

  test "decodes unicode escapes including surrogate pairs" do
    assert JSON.decode!(~s("\\u00e9")) == "é"
    assert JSON.decode!(~s("\\ud83d\\ude00")) == "😀"
    assert JSON.decode!(~s("café 😀")) == "café 😀"
  end

  test "encodes control characters" do
    assert JSON.encode!(<<7>>) == ~s("\\u0007")
  end

  test "decodes numbers" do
    assert JSON.decode!("[-1, 0, 2.5, 1e3, -1.5e-2]") == [-1, 0, 2.5, 1.0e3, -1.5e-2]
  end

  test "decodes whitespace and nesting" do
    assert JSON.decode!(~s( { "a" : [ 1 , { "b" : null } ] } )) == %{"a" => [1, %{"b" => nil}]}
  end
end
