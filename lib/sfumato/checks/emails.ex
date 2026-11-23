defmodule Sfumato.Checks.Emails do
  @moduledoc """
  Détecte les emails personnels exposés dans les métadonnées de commits.

  GitHub a retiré les commits des `PushEvent` de l'API Events (7 oct. 2025).
  On part donc des dépôts où l'utilisateur a poussé récemment (events) et de
  ses propres dépôts, puis on liste ses commits via l'API Commits.
  """

  @behaviour Sfumato.Check

  alias Sfumato.Finding
  alias Sfumato.GitHub.Client

  @max_repos 30

  @impl true
  def name, do: :emails

  @impl true
  def run(user) do
    with {:ok, repos} <- candidate_repos(user) do
      findings =
        repos
        |> Task.async_stream(&commit_emails(&1, user),
          max_concurrency: 5,
          timeout: 30_000,
          on_timeout: :kill_task
        )
        |> Enum.flat_map(fn
          {:ok, list} -> list
          _ -> []
        end)
        |> Enum.frequencies()
        |> Enum.map(&to_finding/1)

      {:ok, findings}
    end
  end

  @doc "Extrait les emails (hors noreply GitHub) d'une liste de commits de l'API."
  @spec extract_emails([map()]) :: [String.t()]
  def extract_emails(commits) do
    commits
    |> Enum.flat_map(fn c ->
      [get_in(c, ["commit", "author", "email"]), get_in(c, ["commit", "committer", "email"])]
    end)
    |> Enum.reject(&(is_nil(&1) or &1 == "" or noreply?(&1)))
    |> Enum.map(&String.downcase/1)
  end

  @doc false
  def noreply?(email), do: String.ends_with?(email, "noreply.github.com")

  # -- internes ---------------------------------------------------------

  defp candidate_repos(user) do
    with {:ok, events} <- Client.get("/users/#{user}/events/public", per_page: 100),
         {:ok, own} <- Client.get("/users/#{user}/repos", per_page: 100, type: "owner") do
      pushed = for %{"type" => "PushEvent", "repo" => %{"name" => n}} <- events, do: n
      owned = for %{"full_name" => n, "fork" => false} <- own, do: n

      {:ok, (pushed ++ owned) |> Enum.uniq() |> Enum.take(@max_repos)}
    end
  end

  defp commit_emails(repo, user) do
    case Client.get("/repos/#{repo}/commits", author: user, per_page: 50) do
      {:ok, commits} when is_list(commits) -> extract_emails(commits)
      _ -> []
    end
  end

  defp to_finding({email, count}) do
    %Finding{
      check: :emails,
      severity: :high,
      title: "Email exposé : #{email}",
      detail:
        "Présent #{count} fois dans les métadonnées de commits publics (auteur ou committer).",
      fix:
        "Activer « Keep my email addresses private » et « Block command line pushes " <>
          "that expose my email » dans Settings > Emails, puis réécrire l'historique " <>
          "avec git filter-repo si nécessaire."
    }
  end
end
