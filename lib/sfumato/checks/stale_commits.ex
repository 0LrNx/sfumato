defmodule Sfumato.Checks.StaleCommits do
  @moduledoc """
  Anciens commits encore servis par GitHub après une correction.

  Réécrire l'historique crée de nouveaux commits, mais GitHub continue de
  servir les anciens à qui connaît leur SHA (liens partagés, caches, PR)
  jusqu'à un nettoyage par son support. Ce check relit les sauvegardes des
  corrections précédentes (`sfumato-backups/`), prend les anciens commits
  qui contenaient les emails remplacés et demande à l'API s'ils existent
  encore.
  """

  @behaviour Sfumato.Check

  alias Sfumato.{Backups, Finding, Git}
  alias Sfumato.Checks.Emails
  alias Sfumato.GitHub.{Client, Repo}

  # Échantillon par dépôt : chaque SHA coûte une requête API.
  @per_repo 20

  @impl true
  def name, do: :stale_commits

  @impl true
  def run(user) do
    with {:ok, profile} <- Client.get("/users/#{user}") do
      login = profile["login"]

      case Backups.resolved_manifests(login, [login, profile["name"]]) do
        [] ->
          {:ok, [],
           %{
             notes: ["Anciens commits : aucune correction précédente dans #{Backups.root()}"],
             problems: []
           }}

        manifests ->
          check_manifests(manifests)
      end
    end
  end

  defp check_manifests(manifests) do
    initial = {[], 0, %{notes: [], problems: []}}

    {records, checked, cov} =
      for m <- manifests, repo <- m["repos"], reduce: initial do
        acc -> check_repo(acc, m, repo)
      end

    known =
      manifests |> Enum.flat_map(& &1["emails"]) |> Enum.map(&String.downcase/1) |> MapSet.new()

    findings =
      records
      |> Emails.extract_occurrences(known)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(&to_finding/1)

    legacy = Enum.count(manifests, & &1["legacy"])

    notes =
      [
        "Anciens commits : #{checked} SHA vérifié(s) (jusqu'à #{@per_repo} par dépôt) " <>
          "dans #{length(manifests)} sauvegarde(s)"
      ] ++
        if(legacy > 0,
          do: ["#{legacy} sauvegarde(s) sans manifeste : emails déduits du nom d'auteur"],
          else: []
        ) ++ Enum.reverse(cov.notes)

    {:ok, findings, %{notes: notes, problems: Enum.reverse(cov.problems)}}
  end

  defp check_repo({records, checked, cov}, manifest, repo) do
    dir = Backups.repo_dir(manifest["dir"], repo)
    emails = manifest["emails"] |> Enum.map(&String.downcase/1) |> MapSet.new()

    cond do
      Repo.kind(repo) != :repo ->
        {records, checked, note(cov, "#{repo} : anciens commits non vérifiables via l'API")}

      not File.dir?(dir) ->
        {records, checked, cov}

      true ->
        case Git.read(dir) do
          {:ok, commits} ->
            commits
            |> Enum.filter(&involves?(&1, emails))
            |> Enum.sort_by(& &1.date, :desc)
            |> Enum.take(@per_repo)
            |> Enum.reduce({records, checked, cov}, &check_sha(&1.sha, repo, &2))

          {:error, out} ->
            {records, checked, problem(cov, "sauvegarde #{dir} illisible : #{out}")}
        end
    end
  end

  defp check_sha(sha, repo, {records, checked, cov}) do
    case Client.get("/repos/#{repo}/commits/#{sha}") do
      {:ok, item} ->
        record = item |> Emails.from_api(repo) |> Map.put(:location, :stale)
        {[record | records], checked + 1, cov}

      {:error, gone} when gone in [:not_found, {:http, 422}] ->
        {records, checked + 1, cov}

      {:error, reason} ->
        {records, checked, problem(cov, "#{repo}@#{String.slice(sha, 0, 7)} : #{format(reason)}")}
    end
  end

  defp involves?(commit, emails),
    do:
      MapSet.member?(emails, String.downcase(commit.author_email)) or
        MapSet.member?(emails, String.downcase(commit.committer_email))

  defp to_finding({email, occurrences}) do
    %Finding{
      check: :stale_commits,
      severity: :high,
      title: "Email encore servi par d'anciens commits : #{email}",
      subject: email,
      detail:
        "#{length(occurrences)} ancien(s) commit(s), remplacé(s) lors d'une correction, " <>
          "restent accessibles sur GitHub par leur SHA (liens partagés, PR, caches).",
      fix:
        "Touche r : recréer le dépôt (sauvegarde, historique corrigé, issues, PR et " <>
          "releases migrées, puis suppression de l'ancien) efface ces commits pour de bon. " <>
          "Impossible si le dépôt a des forks publics : formulaire « Remove sensitive " <>
          "data » du support GitHub, avec les SHA listés ici.",
      occurrences: Enum.sort_by(occurrences, &(&1.date || ""), :desc)
    }
  end

  defp note(cov, text), do: %{cov | notes: [text | cov.notes]}
  defp problem(cov, text), do: %{cov | problems: [text | cov.problems]}

  defp format(reason), do: Client.describe_error(reason)
end
