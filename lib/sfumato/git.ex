defmodule Sfumato.Git do
  @moduledoc """
  Lecture de l'historique complet d'un dépôt distant, via git.

  Le clone est `--mirror` (toutes les refs : branches, tags et, sur GitHub,
  les `refs/pull/*` des PR) et `--filter=blob:none` (commits et arbres
  seulement, sans le contenu des fichiers) : rapide même sur un gros dépôt.
  Le clone est supprimé après lecture.
  """

  @type commit :: %{
          sha: String.t(),
          author_name: String.t(),
          author_email: String.t(),
          committer_name: String.t(),
          committer_email: String.t(),
          date: String.t(),
          message: String.t(),
          # :history si atteignable depuis une branche ou un tag,
          # :pull_request s'il n'existe plus que dans une PR.
          location: :history | :pull_request
        }

  # Champs séparés par US (0x1f), commits par RS (0x1e).
  @format "%H%x1f%an%x1f%ae%x1f%cn%x1f%ce%x1f%aI%x1f%s%x1e"

  @doc """
  Clone `url` et renvoie tous ses commits. `env` complète l'environnement de
  git (ex. : en-tête d'authentification).
  """
  @spec history(String.t(), [{String.t(), String.t()}]) ::
          {:ok, [commit()]} | {:error, String.t()}
  def history(url, env \\ []) do
    dir = Path.join(System.tmp_dir!(), "sfumato-scan-#{System.unique_integer([:positive])}")

    try do
      with {:ok, _} <- git(["clone", "-q", "--mirror", "--filter=blob:none", url, dir], nil, env) do
        read(dir)
      end
    after
      File.rm_rf(dir)
    end
  end

  @doc "Lit tous les commits d'un dépôt local (ex. : une sauvegarde)."
  @spec read(String.t()) :: {:ok, [commit()]} | {:error, String.t()}
  def read(dir) do
    with {:ok, log} <- git(["log", "--all", "--format=#{@format}"], dir),
         {:ok, reachable} <- git(["rev-list", "--branches", "--tags"], dir) do
      reachable = reachable |> String.split("\n", trim: true) |> MapSet.new()
      {:ok, parse(log, reachable)}
    else
      # Dépôt vide : aucune ref, git log échoue.
      {:error, out} -> if empty?(out), do: {:ok, []}, else: {:error, out}
    end
  end

  @doc false
  def parse(log, reachable) do
    log
    |> String.split("\x1e", trim: true)
    |> Enum.map(&String.trim_leading(&1, "\n"))
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn record ->
      [sha, an, ae, cn, ce, date, message] = String.split(record, "\x1f", parts: 7)

      %{
        sha: sha,
        author_name: an,
        author_email: ae,
        committer_name: cn,
        committer_email: ce,
        date: date,
        message: message,
        location: if(MapSet.member?(reachable, sha), do: :history, else: :pull_request)
      }
    end)
  end

  defp empty?(out), do: out =~ "does not have any commits" or out =~ "bad default revision"

  # Jamais d'invite : ni dans le terminal (elle bloquerait sous le TUI), ni
  # fenêtre du gestionnaire d'identifiants pendant un scan.
  @base_env [{"GIT_TERMINAL_PROMPT", "0"}, {"GCM_INTERACTIVE", "never"}]

  defp git(args, dir, env \\ []) do
    opts = [stderr_to_stdout: true, env: @base_env ++ env] ++ if(dir, do: [cd: dir], else: [])

    case System.cmd("git", args, opts) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
