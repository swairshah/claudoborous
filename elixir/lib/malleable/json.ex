defmodule Malleable.JSON do
  @moduledoc """
  Minimal zero-dependency JSON encoder/decoder (Elixir < 1.18 has no built-in JSON).
  Decodes objects to maps with string keys.
  """

  # --- encode ---

  def encode!(value), do: IO.iodata_to_binary(enc(value))

  defp enc(nil), do: "null"
  defp enc(true), do: "true"
  defp enc(false), do: "false"
  defp enc(n) when is_integer(n), do: Integer.to_string(n)
  defp enc(n) when is_float(n), do: Float.to_string(n)
  defp enc(a) when is_atom(a), do: enc(Atom.to_string(a))
  defp enc(s) when is_binary(s), do: [?", escape(s, []), ?"]

  defp enc(list) when is_list(list),
    do: [?[, Enum.intersperse(Enum.map(list, &enc/1), ?,), ?]]

  defp enc(map) when is_map(map) do
    inner =
      map
      |> Enum.map(fn {k, v} -> [enc(to_string(k)), ?:, enc(v)] end)
      |> Enum.intersperse(?,)

    [?{, inner, ?}]
  end

  defp escape(<<>>, acc), do: Enum.reverse(acc)

  defp escape(<<b, rest::binary>>, acc) do
    chunk =
      case b do
        ?" -> "\\\""
        ?\\ -> "\\\\"
        ?\n -> "\\n"
        ?\r -> "\\r"
        ?\t -> "\\t"
        b when b < 0x20 -> "\\u" <> Base.encode16(<<0, b>>, case: :lower)
        _ -> <<b>>
      end

    escape(rest, [chunk | acc])
  end

  # --- decode ---

  def decode!(bin) when is_binary(bin) do
    {value, rest} = value(skip_ws(bin))

    case skip_ws(rest) do
      "" -> value
      other -> raise ArgumentError, "trailing JSON data: #{inspect(binary_part(other, 0, min(20, byte_size(other))))}"
    end
  end

  defp skip_ws(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_ws(rest)
  defp skip_ws(bin), do: bin

  defp value(<<?{, rest::binary>>), do: object(skip_ws(rest), %{})
  defp value(<<?[, rest::binary>>), do: array(skip_ws(rest), [])
  defp value(<<?", rest::binary>>), do: string(rest, [])
  defp value(<<"true", rest::binary>>), do: {true, rest}
  defp value(<<"false", rest::binary>>), do: {false, rest}
  defp value(<<"null", rest::binary>>), do: {nil, rest}
  defp value(bin), do: number(bin)

  defp object(<<?}, rest::binary>>, acc), do: {acc, rest}

  defp object(bin, acc) do
    <<?", rest::binary>> = skip_ws(bin)
    {key, rest} = string(rest, [])
    <<?:, rest::binary>> = skip_ws(rest)
    {val, rest} = value(skip_ws(rest))
    acc = Map.put(acc, key, val)

    case skip_ws(rest) do
      <<?,, rest2::binary>> -> object(skip_ws(rest2), acc)
      <<?}, rest2::binary>> -> {acc, rest2}
    end
  end

  defp array(<<?], rest::binary>>, acc), do: {Enum.reverse(acc), rest}

  defp array(bin, acc) do
    {v, rest} = value(bin)

    case skip_ws(rest) do
      <<?,, rest2::binary>> -> array(skip_ws(rest2), [v | acc])
      <<?], rest2::binary>> -> {Enum.reverse([v | acc]), rest2}
    end
  end

  defp string(<<?", rest::binary>>, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}
  defp string(<<?\\, rest::binary>>, acc), do: escape_seq(rest, acc)
  defp string(<<c, rest::binary>>, acc), do: string(rest, [<<c>> | acc])

  defp escape_seq(<<?u, hex::binary-size(4), rest::binary>>, acc) do
    cp = String.to_integer(hex, 16)

    if cp in 0xD800..0xDBFF do
      # surrogate pair
      <<?\\, ?u, hex2::binary-size(4), rest2::binary>> = rest
      low = String.to_integer(hex2, 16)
      combined = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
      string(rest2, [<<combined::utf8>> | acc])
    else
      string(rest, [<<cp::utf8>> | acc])
    end
  end

  defp escape_seq(<<c, rest::binary>>, acc) do
    ch =
      case c do
        ?" -> "\""
        ?\\ -> "\\"
        ?/ -> "/"
        ?b -> "\b"
        ?f -> "\f"
        ?n -> "\n"
        ?r -> "\r"
        ?t -> "\t"
      end

    string(rest, [ch | acc])
  end

  @number_chars [?0, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?-, ?+, ?., ?e, ?E]

  defp number(bin) do
    {chars, rest} = take_number(bin, [])
    s = chars |> Enum.reverse() |> List.to_string()

    case Integer.parse(s) do
      {i, ""} ->
        {i, rest}

      _ ->
        {f, ""} = Float.parse(normalize_float(s))
        {f, rest}
    end
  end

  defp take_number(<<c, rest::binary>>, acc) when c in @number_chars, do: take_number(rest, [c | acc])
  defp take_number(bin, acc), do: {acc, bin}

  # Float.parse can't handle "1e5" (no decimal point) — normalize to "1.0e5"
  defp normalize_float(s) do
    if String.contains?(s, "."), do: s, else: Regex.replace(~r/[eE]/, s, ".0e", global: false)
  end
end
