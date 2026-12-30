defmodule Mcp.Runtime.Continuation do
  @moduledoc false
  @invalid {:error, -32602, "Invalid or expired request state"}

  def seal(nil, _, _), do: {:error, -32603, "Missing continuation key"}

  def seal(secret, x, {requests, state}) do
    data =
      JSON.encode!(%{
        "requests" => requests,
        "state" => state,
        "expires" => System.system_time(:second) + 300
      })

    iv = :crypto.strong_rand_bytes(12)

    {cipher, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, secret, iv, data, binding_data(x), true)

    {:ok, Base.url_encode64(iv <> tag <> cipher, padding: false)}
  end

  def open(secret, x, {token, responses}) do
    with {:ok, <<iv::binary-size(12), tag::binary-size(16), cipher::binary>>} <-
           Base.url_decode64(token, padding: false),
         data when is_binary(data) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             secret,
             iv,
             cipher,
             binding_data(x),
             tag,
             false
           ),
         {:ok, %{"requests" => requests, "state" => state, "expires" => expiry}} <-
           JSON.decode(data),
         true <- expiry > System.system_time(:second),
         true <-
           Enum.all?(requests, fn {key, request} ->
             Mcp.Wire.elicitation_response?(request["params"], responses[key])
           end) do
      {:ok, %{state: state, responses: Map.take(responses, Map.keys(requests))}}
    else
      _ -> @invalid
    end
  rescue
    _ -> @invalid
  end

  defp binding_data(x) do
    args = Map.drop(x.params, ["_meta", "inputResponses", "requestState"])

    :erlang.term_to_binary({x.ctx.principal, Enum.sort(x.ctx.grants), x.method, args}, [
      :deterministic
    ])
  end
end
