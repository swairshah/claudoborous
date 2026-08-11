defmodule Malleable.Tool do
  @moduledoc """
  Behaviour every tool module implements — static or hot-loaded at runtime.

  `params/0` uses a compact spec: %{"name" => type} where type is one of
  "string" | "number" | "boolean" | "list" | "map", with a trailing "?" for
  optional params (e.g. %{"path" => "string", "limit" => "number?"}).
  """

  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback params() :: %{optional(String.t()) => String.t()}
  @callback run(args :: map(), ctx :: map()) :: String.t()

  @result_limit 30_000

  @doc "Convert a tool module into an Anthropic API tool schema."
  def to_schema(mod) do
    {props, required} =
      Enum.reduce(mod.params(), {%{}, []}, fn {key, type}, {props, req} ->
        optional? = String.ends_with?(type, "?")
        base = String.trim_trailing(type, "?")
        props = Map.put(props, key, type_spec(base))
        req = if optional?, do: req, else: [key | req]
        {props, req}
      end)

    %{
      "name" => mod.name(),
      "description" => mod.description(),
      "input_schema" => %{
        "type" => "object",
        "properties" => props,
        "required" => Enum.sort(required)
      }
    }
  end

  defp type_spec("number"), do: %{"type" => "integer"}
  defp type_spec("boolean"), do: %{"type" => "boolean"}
  defp type_spec("list"), do: %{"type" => "array", "items" => %{"type" => "string"}}
  defp type_spec("map"), do: %{"type" => "object"}
  defp type_spec(_), do: %{"type" => "string"}

  @doc """
  Run a tool, containing any crash. Exceptions come back as an error string
  with the stack trace so the model can debug (and fix) its own tools.
  """
  def execute(mod, args, ctx) do
    try do
      case mod.run(args, ctx) do
        result when is_binary(result) -> result
        other -> inspect(other, limit: 100, printable_limit: 4096)
      end
    rescue
      e -> "error: " <> Exception.format(:error, e, trim_stack(__STACKTRACE__))
    catch
      kind, reason -> "error: " <> Exception.format(kind, reason, trim_stack(__STACKTRACE__))
    end
    |> sanitize()
    |> truncate()
  end

  @doc "Dispatch helper used by generated dynamic tool modules."
  def invoke(handler, args, ctx) when is_function(handler) do
    case Function.info(handler, :arity) do
      {:arity, 1} -> handler.(args)
      {:arity, 2} -> handler.(args, ctx)
      {:arity, n} -> raise ArgumentError, "tool fn must have arity 1 (args) or 2 (args, ctx), got #{n}"
    end
  end

  def invoke(_other, _args, _ctx) do
    raise ArgumentError, "tool code must evaluate to an anonymous function (fn args -> ... end)"
  end

  defp trim_stack(stack), do: Enum.take(stack, 8)

  defp truncate(s) do
    if byte_size(s) > @result_limit do
      String.slice(s, 0, @result_limit) <> "\n...(truncated)"
    else
      s
    end
  end

  # tool output (e.g. bash) may not be valid UTF-8; scrub before JSON-encoding
  defp sanitize(s) do
    if String.valid?(s) do
      s
    else
      s |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join(<<0xFFFD::utf8>>)
    end
  end
end
