defmodule Sfumato.GitHub.Repo do
  @moduledoc """
  Identifiants des dépôts git hébergés par GitHub, tels qu'affichés et
  manipulés par sfumato :

    * `owner/nom` : dépôt ;
    * `owner/nom.wiki` : wiki du dépôt (un dépôt git à part) ;
    * `gist:owner/id` : gist (aussi un dépôt git).
  """

  @type id :: String.t()

  @doc "URL git (HTTPS) du dépôt."
  @spec remote_url(id()) :: String.t()
  def remote_url("gist:" <> rest), do: "https://gist.github.com/#{gist_id(rest)}.git"
  def remote_url(repo), do: "https://github.com/#{repo}.git"

  @doc "Propriétaire du dépôt."
  @spec owner(id()) :: String.t()
  def owner("gist:" <> rest), do: rest |> String.split("/") |> hd()
  def owner(repo), do: repo |> String.split("/") |> hd()

  @doc "Lien web vers un commit, ou nil quand GitHub n'en a pas de stable (wiki)."
  @spec commit_url(id(), String.t()) :: String.t() | nil
  def commit_url("gist:" <> rest, sha), do: "https://gist.github.com/#{rest}/#{sha}"

  def commit_url(repo, sha) do
    if kind(repo) == :wiki, do: nil, else: "https://github.com/#{repo}/commit/#{sha}"
  end

  @doc "Nature du dépôt."
  @spec kind(id()) :: :repo | :wiki | :gist
  def kind("gist:" <> _), do: :gist

  def kind(repo) do
    if String.ends_with?(repo, ".wiki"), do: :wiki, else: :repo
  end

  defp gist_id(rest), do: rest |> String.split("/") |> List.last()
end
