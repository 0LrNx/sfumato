defmodule Sfumato.Checks.Emails do
  @moduledoc """
  Détecte les emails personnels exposés dans les métadonnées de commits.

  GitHub a retiré les commits des `PushEvent` de l'API Events (7 oct. 2025).
  On part donc des dépôts où l'utilisateur a poussé récemment (events) et de
  ses propres dépôts, puis on liste ses commits via l'API Commits.

  Chaque finding garde la liste des commits concernés (`occurrences`).
  """

  @behaviour Sfumato.Check

  alias Sfumato.Finding
  alias Sfumato.GitHub.Client

  @max_repos 30
  @commits_per_repo 50

  @impl true
  def name, do: :emails

  @impl true
  def run(user) do
    with {:ok, repos} <- candidate_repos(user) do
      findings =
        repos
        |> Task.async_stream(&repo_occurrences(&1, user),
          max_concurrency: 5,
          timeout: 30_000,
          on_timeout: :kill_task
        )
        |> Enum.flat_map(fn
          {:ok, list} -> list
          _ -> []
        end)
        |> Enum.group_by(fn {email, _occ} -> email end, fn {_email, occ} -> occ end)
        |> Enum.map(&to_finding/1)

      {:ok, findings}
    end
  end

  @doc """
  Extrait, pour une liste de commits de l'API d'un dépôt, les couples
  `{email, occurrence}` (hors noreply GitHub). Un email à la fois auteur et
  committer d'un même commit donne une seule occurrence avec les deux rôles.
  """
  @spec extract_occurrences([map()], String.t()) :: [{String.t(), Finding.occurrence()}]
  def extract_occurrences(commits, repo) do
    Enum.flat_map(commits, fn commit ->
      [author: email_at(commit, "author"), committer: email_at(commit, "committer")]
      |> Enum.reject(fn {_role, email} -> is_nil(email) end)
      |> Enum.group_by(fn {_role, email} -> email end, fn {role, _email} -> role end)
      |> Enum.map(fn {email, roles} -> {email, occurrence(commit, repo, roles)} end)
    end)
  end

  # `noreply@github.com` : committer des commits faits via l'interface web.
  @doc false
  def noreply?(email),
    do: email == "noreply@github.com" or String.ends_with?(email, "noreply.github.com")

  # -- internes ---------------------------------------------------------

  defp candidate_repos(user) do
    with {:ok, events} <- Client.get("/users/#{user}/events/public", per_page: 100),
         {:ok, own} <- Client.get("/users/#{user}/repos", per_page: 100, type: "owner") do
      pushed = for %{"type" => "PushEvent", "repo" => %{"name" => n}} <- events, do: n
      owned = for %{"full_name" => n, "fork" => false} <- own, do: n

      {:ok, (pushed ++ owned) |> Enum.uniq() |> Enum.take(@max_repos)}
    end
  end

  defp repo_occurrences(repo, user) do
    case Client.get("/repos/#{repo}/commits", author: user, per_page: @commits_per_repo) do
      {:ok, commits} when is_list(commits) -> extract_occurrences(commits, repo)
      _ -> []
    end
  end

  defp email_at(commit, role) do
    case get_in(commit, ["commit", role, "email"]) do
      email when is_binary(email) and email != "" ->
        email = String.downcase(email)
        if noreply?(email), do: nil, else: email

      _ ->
        nil
    end
  end

  defp occurrence(commit, repo, roles) do
    %{
      repo: repo,
      sha: commit["sha"] || "",
      url: commit["html_url"],
      date: get_in(commit, ["commit", "author", "date"]),
      message: commit |> get_in(["commit", "message"]) |> first_line(),
      roles: roles
    }
  end

  defp first_line(nil), do: ""
  defp first_line(message), do: message |> String.split("\n", parts: 2) |> hd() |> String.trim()

  defp to_finding({email, occurrences}) do
    # Plus récents d'abord (dates ISO 8601 : l'ordre lexical suffit).
    occurrences = Enum.sort_by(occurrences, &(&1.date || ""), :desc)
    repo_count = occurrences |> Enum.map(& &1.repo) |> Enum.uniq() |> length()

    %Finding{
      check: :emails,
      severity: :high,
      title: "Email exposé : #{email}",
      subject: email,
      detail:
        "Présent dans #{length(occurrences)} commit(s) publics sur #{repo_count} dépôt(s) " <>
          "(auteur ou committer). Scan limité aux #{@max_repos} premiers dépôts et " <>
          "#{@commits_per_repo} commits par dépôt.",
      fix:
        "Activer « Keep my email addresses private » et « Block command line pushes " <>
          "that expose my email » dans Settings > Emails, puis réécrire l'historique " <>
          "avec git filter-repo si nécessaire.",
      occurrences: occurrences
    }
  end
end
