defmodule Sfumato.GitHub.Client do
  @moduledoc """
  Client minimal pour l'API REST GitHub.

  TODO : pagination (header `link`) et suivi du rate limit
  (`x-ratelimit-remaining`).
  """

  @spec get(String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def get(path, params \\ []) do
    case Req.get(new(), url: path, params: params) do
      {:ok, %Req.Response{status: 200, body: body}} -> {:ok, body}
      {:ok, %Req.Response{status: 404}} -> {:error, :not_found}
      # 409 = dépôt vide : pas une erreur
      {:ok, %Req.Response{status: 409}} -> {:ok, []}
      {:ok, %Req.Response{status: status}} when status in [403, 429] -> {:error, :rate_limited}
      {:ok, %Req.Response{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp new do
    req =
      Req.new(
        base_url: "https://api.github.com",
        headers: [accept: "application/vnd.github+json"]
      )

    case System.get_env("GITHUB_TOKEN") do
      nil -> req
      "" -> req
      token -> Req.merge(req, auth: {:bearer, token})
    end
  end
end
