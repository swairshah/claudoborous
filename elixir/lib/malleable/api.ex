defmodule Malleable.API do
  @moduledoc "Anthropic Messages API client over OTP's :httpc (no deps)."

  alias Malleable.JSON

  @url "https://api.anthropic.com/v1/messages"
  @max_attempts 3

  def default_model, do: System.get_env("MALLEABLE_MODEL") || "claude-opus-4-5"

  def chat(messages, system, tools, opts \\ []) do
    case System.get_env("ANTHROPIC_API_KEY") do
      key when key in [nil, ""] ->
        {:error, "ANTHROPIC_API_KEY is not set"}

      key ->
        body =
          JSON.encode!(%{
            "model" => opts[:model] || default_model(),
            "max_tokens" => 8192,
            "system" => system,
            "messages" => messages,
            "tools" => tools
          })

        attempt(key, body, 1)
    end
  end

  defp attempt(key, body, n) do
    case request(key, body) do
      {:ok, _} = ok ->
        ok

      {:retryable, _reason} when n < @max_attempts ->
        Process.sleep(2000 * n)
        attempt(key, body, n + 1)

      {:retryable, reason} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request(key, body) do
    configure_proxy()

    headers = [
      {~c"x-api-key", String.to_charlist(key)},
      {~c"anthropic-version", ~c"2023-06-01"}
    ]

    req = {String.to_charlist(@url), headers, ~c"application/json", body}
    http_opts = [ssl: ssl_opts(), timeout: 300_000, connect_timeout: 15_000]

    case :httpc.request(:post, req, http_opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _hdrs, resp}} ->
        {:ok, JSON.decode!(resp)}

      {:ok, {{_, status, _}, _hdrs, resp}} when status in [429, 500, 529] ->
        {:retryable, "HTTP #{status}: #{resp}"}

      {:ok, {{_, status, _}, _hdrs, resp}} ->
        {:error, "HTTP #{status}: #{resp}"}

      {:error, reason} ->
        {:retryable, "transport error: #{inspect(reason)}"}
    end
  end

  defp ssl_opts do
    cacert =
      cond do
        file = System.get_env("SSL_CERT_FILE") -> [cacertfile: String.to_charlist(file)]
        File.exists?("/etc/ssl/certs/ca-certificates.crt") -> [cacertfile: ~c"/etc/ssl/certs/ca-certificates.crt"]
        true -> [cacerts: :public_key.cacerts_get()]
      end

    [
      verify: :verify_peer,
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ cacert
  end

  defp configure_proxy do
    case System.get_env("HTTPS_PROXY") || System.get_env("https_proxy") do
      nil ->
        :ok

      url ->
        uri = URI.parse(url)

        if uri.host do
          :httpc.set_options(https_proxy: {{String.to_charlist(uri.host), uri.port || 8080}, []})
        end
    end
  end
end
