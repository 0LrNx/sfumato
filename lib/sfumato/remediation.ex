defmodule Sfumato.Remediation do
  @moduledoc """
  Aide à corriger les emails exposés : mailmap pour `git filter-repo` et
  commandes de réécriture par dépôt.

  Rien ici n'exécute de commande git : un push forcé est irréversible, on se
  contente de préparer ce que l'utilisateur lancera lui-même.
  """

  alias Sfumato.Finding

  @doc "Adresse noreply GitHub d'un compte (`ID+login@users.noreply.github.com`)."
  @spec noreply_email(integer(), String.t()) :: String.t()
  def noreply_email(id, login), do: "#{id}+#{login}@users.noreply.github.com"

  @doc "Vrai si le dépôt `owner/nom` appartient à `user` (donc réécrivable par lui)."
  @spec owned?(String.t(), String.t()) :: boolean()
  def owned?(repo, user) do
    case String.split(repo, "/", parts: 2) do
      [owner, _name] -> String.downcase(owner) == String.downcase(user)
      _ -> false
    end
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
    url = "https://github.com/#{repo}.git"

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
  `login` où ils apparaissent.
  """
  @spec fix_plan([Finding.t()], String.t()) :: %{emails: [String.t()], repos: [String.t()]}
  def fix_plan(findings, login) do
    {mine, _unsure} = split_emails(findings)

    repos =
      for f <- mine, occ <- f.occurrences, owned?(occ.repo, login), uniq: true, do: occ.repo

    %{emails: Enum.map(mine, & &1.subject), repos: Enum.sort(repos)}
  end

  # {emails à l'utilisateur, emails vus seulement comme committer}
  defp split_emails(findings) do
    findings
    |> Enum.filter(&(&1.check == :emails and is_binary(&1.subject)))
    |> Enum.split_with(&authored?/1)
  end

  defp authored?(%Finding{occurrences: occs}), do: Enum.any?(occs, &(:author in &1.roles))
end
