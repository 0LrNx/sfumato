defmodule Sfumato.Backups do
  @moduledoc """
  Sauvegardes faites avant chaque correction automatique.

  Chaque correction crée `sfumato-backups/<date>/` avec un clone mirror par
  dépôt et un `manifest.json` (compte, emails remplacés, dépôts). Les scans
  suivants s'en servent pour rechercher ces anciens emails et vérifier si
  les anciens commits sont encore servis par GitHub.
  """

  @manifest "manifest.json"

  @doc "Dossier racine des sauvegardes (relatif au dossier courant)."
  @spec root() :: String.t()
  def root, do: Path.expand("sfumato-backups")

  @doc "Crée un nouveau dossier de sauvegarde horodaté et y écrit le manifeste."
  @spec create(String.t(), [String.t()], String.t(), [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def create(login, emails, noreply, repos) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    dir = Path.join(root(), stamp)

    manifest = %{login: login, emails: emails, noreply: noreply, repos: repos, date: stamp}

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(Path.join(dir, @manifest), Jason.encode!(manifest, pretty: true)) do
      {:ok, dir}
    end
  end

  @doc """
  Manifestes des corrections faites pour `login`, avec leur dossier (`dir`).

  Une sauvegarde antérieure aux manifestes (dossier sans `manifest.json`)
  est renvoyée avec `"legacy" => true`, `"emails" => nil` et les dépôts de
  `login` déduits des noms de dossiers : à l'appelant de retrouver les
  emails.
  """
  @spec manifests(String.t()) :: [map()]
  def manifests(login) do
    root()
    |> Path.join("*")
    |> Path.wildcard()
    |> Enum.filter(&File.dir?/1)
    |> Enum.flat_map(&read_manifest(&1, login))
  end

  defp read_manifest(dir, login) do
    path = Path.join(dir, @manifest)

    if File.exists?(path) do
      with {:ok, json} <- File.read(path),
           {:ok, %{"login" => l} = m} <- Jason.decode(json),
           true <- same?(l, login) do
        [Map.put(m, "dir", dir)]
      else
        _ -> []
      end
    else
      legacy(dir, login)
    end
  end

  defp legacy(dir, login) do
    repos =
      for path <- Path.wildcard(Path.join(dir, "*.git")),
          [owner, name] <- [path |> Path.basename(".git") |> String.split("__", parts: 2)],
          same?(owner, login),
          do: "#{owner}/#{name}"

    if repos == [],
      do: [],
      else: [
        %{"login" => login, "dir" => dir, "repos" => repos, "emails" => nil, "legacy" => true}
      ]
  end

  @doc """
  Comme `manifests/1`, mais complète les emails des sauvegardes sans
  manifeste : ceux des commits sauvegardés dont le nom d'auteur ou de
  committer figure dans `names` (login, nom du profil), hors noreply.
  """
  @spec resolved_manifests(String.t(), [String.t()]) :: [map()]
  def resolved_manifests(login, names) do
    names = names |> Enum.filter(&is_binary/1) |> Enum.map(&normalize/1) |> MapSet.new()

    for m <- manifests(login) do
      if m["emails"], do: m, else: %{m | "emails" => emails_by_name(m, names)}
    end
  end

  defp emails_by_name(manifest, names) do
    manifest["repos"]
    |> Enum.flat_map(fn repo ->
      case Sfumato.Git.read(repo_dir(manifest["dir"], repo)) do
        {:ok, commits} ->
          for c <- commits,
              {name, email} <- [
                {c.author_name, c.author_email},
                {c.committer_name, c.committer_email}
              ],
              MapSet.member?(names, normalize(name)),
              do: String.downcase(email)

        {:error, _} ->
          []
      end
    end)
    |> Enum.reject(&(&1 == "" or Sfumato.Checks.Emails.noreply?(&1)))
    |> Enum.uniq()
  end

  defp normalize(s), do: s |> to_string() |> String.trim() |> String.downcase()

  defp same?(a, b), do: String.downcase(a) == String.downcase(b)

  @doc "Chemin de la sauvegarde de `repo` dans `backup_dir`."
  @spec repo_dir(String.t(), String.t()) :: String.t()
  def repo_dir(backup_dir, repo), do: Path.join(backup_dir, backup_name(repo))

  @doc "Nom de dossier d'un dépôt dans une sauvegarde : `owner/nom` -> `owner__nom.git`."
  @spec backup_name(String.t()) :: String.t()
  def backup_name(repo), do: String.replace(repo, ["/", ":"], "__") <> ".git"
end
