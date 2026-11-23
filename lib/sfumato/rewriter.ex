defmodule Sfumato.Rewriter do
  @moduledoc """
  Réécrit l'historique d'un dépôt pour remplacer des emails par l'adresse
  noreply, puis pousse le résultat en force.

  N'utilise que git (`filter-branch` est livré avec git) : pas de Python ni
  de `git filter-repo` à installer.

  Pour chaque dépôt :
    1. `backup` : clone mirror complet, conservé dans `backup_root` ;
    2. `rewrite` : copie de travail de la sauvegarde, réécriture des
       emails auteur et committer (comparaison insensible à la casse) ;
    3. `push` : push forcé des branches puis des tags (pas `--mirror` :
       les `refs/pull/*` de GitHub sont en lecture seule).

  Si rien n'a changé, rien n'est poussé.
  """

  @type step :: :backup | :rewrite | :push
  @type result :: {:ok, :rewritten | :unchanged} | {:error, step(), String.t()}

  # Jamais d'invite interactive : elle bloquerait sous le TUI. Le
  # gestionnaire d'identifiants de git (fenêtre/navigateur) reste utilisable.
  @git_env [{"GIT_TERMINAL_PROMPT", "0"}, {"FILTER_BRANCH_SQUELCH_WARNING", "1"}]

  @doc """
  Réécrit `repo` (`owner/nom`).

  Options :
    * `:backup_root` (requis) : dossier des sauvegardes ;
    * `:remote_url` : URL du dépôt (défaut : GitHub en HTTPS) ;
    * `:notify` : fonction appelée avec chaque étape au démarrage.
  """
  @spec run(String.t(), [String.t()], String.t(), keyword()) :: result()
  def run(repo, emails, noreply, opts) do
    url = Keyword.get(opts, :remote_url, "https://github.com/#{repo}.git")
    notify = Keyword.get(opts, :notify, fn _step -> :ok end)
    backup = Path.join(Keyword.fetch!(opts, :backup_root), backup_name(repo))
    work = Path.join(System.tmp_dir!(), "sfumato-work-#{System.unique_integer([:positive])}")

    try do
      with :ok <- step(notify, :backup, fn -> git(["clone", "--mirror", url, backup]) end),
           :ok <- step(notify, :rewrite, fn -> git(["clone", "--mirror", backup, work]) end),
           {:ok, changed?} <- rewrite(work, emails, noreply) do
        if changed?, do: push(notify, work, url), else: {:ok, :unchanged}
      end
    after
      File.rm_rf(work)
    end
  end

  @doc "Script `--env-filter` qui remplace les emails auteur et committer."
  @spec env_filter([String.t()], String.t()) :: String.t()
  def env_filter(emails, noreply) do
    patterns = Enum.map_join(emails, "|", &glob/1)

    for var <- ["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"], into: "" do
      ~s(case "$#{var}" in #{patterns}\) #{var}=#{shell_quote(noreply)}; export #{var};; esac\n)
    end
  end

  @doc """
  Motif `case` shell insensible à la casse : `Moi@x.fr` -> `[mM][oO][iI]@[xX].[fF][rR]`.
  Les autres caractères sont échappés pour rester littéraux.
  """
  @spec glob(String.t()) :: String.t()
  def glob(email) do
    email
    |> String.graphemes()
    |> Enum.map_join(fn c ->
      {down, up} = {String.downcase(c), String.upcase(c)}

      cond do
        down != up -> "[#{down}#{up}]"
        c =~ ~r/^[A-Za-z0-9@._+-]$/ -> c
        true -> "\\" <> c
      end
    end)
  end

  @doc "Nom du dossier de sauvegarde : `owner/nom` -> `owner__nom.git`."
  @spec backup_name(String.t()) :: String.t()
  def backup_name(repo), do: String.replace(repo, "/", "__") <> ".git"

  # -- internes ---------------------------------------------------------

  defp rewrite(work, emails, noreply) do
    args =
      ["filter-branch", "-f", "--env-filter", env_filter(emails, noreply)] ++
        ["--tag-name-filter", "cat", "--", "--branches", "--tags"]

    case git(args, work) do
      {:ok, out} -> {:ok, String.contains?(out, "was rewritten")}
      {:error, out} -> {:error, :rewrite, out}
    end
  end

  defp push(notify, work, url) do
    notify.(:push)

    with {:ok, _} <- git(["push", "--force", url, "--all"], work),
         {:ok, _} <- git(["push", "--force", url, "--tags"], work) do
      {:ok, :rewritten}
    else
      {:error, out} -> {:error, :push, out}
    end
  end

  defp step(notify, name, fun) do
    notify.(name)

    case fun.() do
      {:ok, _} -> :ok
      {:error, out} -> {:error, name, out}
    end
  end

  defp git(args, dir \\ nil) do
    opts = [stderr_to_stdout: true, env: @git_env] ++ if(dir, do: [cd: dir], else: [])

    case System.cmd("git", args, opts) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
end
