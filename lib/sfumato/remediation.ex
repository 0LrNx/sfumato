defmodule Sfumato.Remediation do
  @moduledoc """
  Décide quoi corriger à partir des findings, sans rien exécuter :

    * `fix_plan/2` et `recreate_plan/2` : emails et dépôts à traiter par
      `Sfumato.Rewriter` et `Sfumato.Recreator` ;
    * `mailmap/2` et `repo_commands/2` : correction manuelle avec
      `git filter-repo`.

  Seuls les emails vus au moins une fois comme auteur sont remplacés
  d'office : un email vu seulement comme committer peut être celui d'un
  mainteneur ou d'une CI.
  """

  alias Sfumato.Finding
  alias Sfumato.GitHub.Repo

  @doc "Adresse noreply GitHub d'un compte (`ID+login@users.noreply.github.com`)."
  @spec noreply_email(integer(), String.t()) :: String.t()
  def noreply_email(id, login), do: "#{id}+#{login}@users.noreply.github.com"

  @doc """
  Vrai si le dépôt (ou wiki, ou gist : voir `Sfumato.GitHub.Repo`) appartient
  à `user`, donc réécrivable par lui.
  """
  @spec owned?(String.t(), String.t()) :: boolean()
  def owned?(repo, user) do
    String.contains?(repo, "/") and String.downcase(Repo.owner(repo)) == String.downcase(user)
  end

  @doc """
  Génère un mailmap qui remplace chaque email exposé par l'adresse noreply.

  Seule l'adresse est remplacée (`<nouvelle> <ancienne>`) : les noms restent
  intacts. Un email vu uniquement comme committer peut appartenir à
  quelqu'un d'autre (mainteneur qui a mergé, CI…) : il est mis en
  commentaire, à décommenter après vérification.
  """
  @spec mailmap([Finding.t()], String.t()) :: String.t()
  def mailmap(findings, noreply) do
    {mine, unsure} = split_emails(findings)

    lines =
      Enum.map(mine, &"<#{noreply}> <#{&1.subject}>") ++
        Enum.map(
          unsure,
          &"# À vérifier (vu seulement comme committer) : <#{noreply}> <#{&1.subject}>"
        )

    Enum.join(
      [
        "# Mailmap généré par sfumato, pour : git filter-repo --mailmap <ce fichier>",
        "# Format : <nouvelle adresse> <ancienne adresse>" | lines
      ],
      "\n"
    ) <> "\n"
  end

  @doc "Commandes pour réécrire un dépôt avec le mailmap situé à `mailmap_path`."
  @spec repo_commands(String.t(), String.t()) :: [String.t()]
  def repo_commands(repo, mailmap_path) do
    dir = repo |> String.split("/") |> List.last()
    url = Repo.remote_url(repo)

    [
      "git clone --mirror #{url}",
      "cd #{dir}.git",
      ~s(git filter-repo --mailmap "#{mailmap_path}"),
      # filter-repo supprime le remote origin (garde-fou contre un push
      # accidentel) : on le recrée, sans la config mirror du clone.
      "git remote add origin #{url}",
      # Pas de --mirror au push : les refs/pull/* sont en lecture seule.
      "git push --force --all origin",
      "git push --force --tags origin"
    ]
  end

  @doc """
  Ce que la correction automatique va faire : les emails à remplacer (ceux
  vus au moins une fois comme auteur, donc à l'utilisateur) et les dépôts de
  `login` où ils apparaissent dans une branche ou un tag. Les commits qui ne
  vivent plus que dans une PR ne sont pas réécrivables (`refs/pull/*` en
  lecture seule).
  """
  @spec fix_plan([Finding.t()], String.t()) :: %{emails: [String.t()], repos: [String.t()]}
  def fix_plan(findings, login) do
    {mine, _unsure} = split_emails(findings)

    repos =
      for f <- mine,
          occ <- f.occurrences,
          Map.get(occ, :location, :history) == :history,
          Map.get(occ, :managed, false) or owned?(occ.repo, login),
          uniq: true,
          do: occ.repo

    %{emails: Enum.map(mine, & &1.subject), repos: Enum.sort(repos)}
  end

  @doc """
  Ce que la recréation va traiter :

    * `repos` : dépôts où un email exposé apparaît encore, sous toute forme
      (historique, PR, anciens commits, wiki, recréé avec son dépôt). Les
      droits d'administration sont vérifiés ensuite par le TUI ;
    * `emails` : emails à remplacer ;
    * `old_shas` : par dépôt, SHA qui doivent être introuvables après coup ;
    * `counts` : par dépôt, nombre de commits exposés (wiki compris).

  Les gists ne sont pas concernés.
  """
  @spec recreate_plan([Finding.t()], String.t()) :: %{
          emails: [String.t()],
          repos: [String.t()],
          old_shas: %{String.t() => [String.t()]},
          counts: %{String.t() => non_neg_integer()}
        }
  def recreate_plan(findings, _login) do
    {mine, _unsure} = split_emails(findings)
    stale = Enum.filter(findings, &(&1.check == :stale_commits and is_binary(&1.subject)))

    occurrences =
      for f <- mine ++ stale,
          occ <- f.occurrences,
          Repo.kind(occ.repo) in [:repo, :wiki],
          do: {String.replace_suffix(occ.repo, ".wiki", ""), occ}

    old_shas =
      occurrences
      |> Enum.filter(fn {_repo, occ} -> Repo.kind(occ.repo) == :repo end)
      |> Enum.group_by(&elem(&1, 0), fn {_repo, occ} -> occ.sha end)
      |> Map.new(fn {repo, shas} -> {repo, Enum.uniq(shas)} end)

    %{
      emails: (mine ++ stale) |> Enum.map(& &1.subject) |> Enum.uniq(),
      repos: occurrences |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort(),
      old_shas: old_shas,
      counts:
        occurrences
        |> Enum.uniq_by(fn {repo, occ} -> {repo, occ.repo, occ.sha} end)
        |> Enum.frequencies_by(&elem(&1, 0))
    }
  end

  @doc """
  Dépôts où un email exposé apparaît mais que `recreate_plan/2` écarte, avec
  la raison : email vu seulement comme committer (peut-être pas le tien).
  Les dépôts sans droits d'administration sont écartés par le TUI, qui les
  connaît via l'API. Les gists ne sont pas listés.
  """
  @spec recreate_skipped([Finding.t()], String.t()) :: [{String.t(), String.t()}]
  def recreate_skipped(findings, login) do
    plan = recreate_plan(findings, login)
    planned = MapSet.new(plan.repos, &String.downcase/1)
    {_mine, unsure} = split_emails(findings)
    unsure = MapSet.new(unsure, & &1.subject)

    for f <- findings,
        f.check in [:emails, :stale_commits],
        occ <- f.occurrences,
        Repo.kind(occ.repo) in [:repo, :wiki],
        repo = String.replace_suffix(occ.repo, ".wiki", ""),
        not MapSet.member?(planned, String.downcase(repo)),
        reason = skip_reason(f, unsure),
        uniq: true do
      {repo, reason}
    end
    |> Enum.uniq_by(fn {repo, _} -> String.downcase(repo) end)
    |> Enum.sort()
  end

  defp skip_reason(f, unsure) do
    cond do
      MapSet.member?(unsure, f.subject) ->
        "#{f.subject} n'y est que committer (pas forcément ton email)"

      true ->
        "non traité"
    end
  end

  @doc """
  Dépôts recréables : ceux où l'utilisateur est admin, publics comme privés
  (un privé est moins exposé, mais le deviendrait s'il était rendu public).
  `visibility` associe chaque dépôt à `:public`, `:private`,
  `{:not_admin, owner}` ou `:unknown` (introuvable, erreur).
  """
  @spec exposed_repos([String.t()], %{String.t() => term()}) ::
          [String.t()]
  def exposed_repos(repos, visibility),
    do: Enum.filter(repos, &(Map.get(visibility, &1) in [:public, :private]))

  # {emails à l'utilisateur, emails vus seulement comme committer}
  defp split_emails(findings) do
    findings
    |> Enum.filter(&(&1.check == :emails and is_binary(&1.subject)))
    |> Enum.split_with(&authored?/1)
  end

  defp authored?(%Finding{occurrences: occs}), do: Enum.any?(occs, &(:author in &1.roles))
end
