defmodule Sfumato.Rewriter do
  @moduledoc """
  Réécrit l'historique d'un dépôt pour remplacer des emails par l'adresse
  noreply, puis pousse le résultat en force.

  N'utilise que git (`fast-export` / `fast-import`) : pas de Python ni de
  `git filter-repo` à installer.

  Pour chaque dépôt :
    1. `backup` : clone mirror complet, conservé dans `backup_root` ;
    2. `rewrite` : copie de travail de la sauvegarde, réécriture des
       emails auteur, committer et tagger (casse ignorée) ;
    3. `push` : push forcé des branches puis des tags (pas `--mirror` :
       les `refs/pull/*` de GitHub sont en lecture seule).

  Si rien n'a changé, rien n'est poussé.
  """

  alias Sfumato.{Backups, Cmd}
  alias Sfumato.GitHub.{Client, Repo}

  @type step :: :backup | :rewrite | :push
  @type result :: {:ok, :rewritten | :unchanged} | {:error, step(), String.t()}

  # Jamais d'invite dans le terminal : elle bloquerait sous le TUI.
  @git_env [{"GIT_TERMINAL_PROMPT", "0"}]

  # Au-delà, la commande est considérée comme bloquée et tuée.
  @timeout :timer.minutes(10)

  @doc """
  Réécrit `repo` (dépôt, wiki ou gist : voir `Sfumato.GitHub.Repo`).

  Options :
    * `:backup_root` (requis) : dossier des sauvegardes ;
    * `:remote_url` : URL du dépôt (défaut : GitHub en HTTPS) ;
    * `:notify` : fonction appelée avec chaque étape au démarrage ;
    * `:auth_env` : environnement git d'authentification (défaut : le jeton
      GitHub de sfumato, voir `Sfumato.GitHub.Client.git_auth_env/0`).
  """
  @spec run(String.t(), [String.t()], String.t(), keyword()) :: result()
  def run(repo, emails, noreply, opts) do
    url = Keyword.get(opts, :remote_url, Repo.remote_url(repo))
    notify = Keyword.get(opts, :notify, fn _step -> :ok end)
    auth = auth_env(Keyword.get_lazy(opts, :auth_env, &Client.git_auth_env/0))
    backup = Backups.repo_dir(Keyword.fetch!(opts, :backup_root), repo)
    work = Path.join(System.tmp_dir!(), "sfumato-work-#{System.unique_integer([:positive])}")

    try do
      with :ok <-
             step(notify, :backup, fn -> git(["clone", "--mirror", url, backup], nil, auth) end),
           :ok <- step(notify, :rewrite, fn -> git(["clone", "--mirror", backup, work]) end),
           {:ok, changed?} <- rewrite(work, emails, noreply) do
        if changed?, do: push(notify, work, url, auth), else: {:ok, :unchanged}
      end
    after
      File.rm_rf(work)
    end
  end

  # Avec un jeton, aucune fenêtre du gestionnaire d'identifiants : elle
  # pourrait s'ouvrir derrière VS Code et bloquer la correction sans qu'on
  # la voie.
  defp auth_env([]), do: []
  defp auth_env(env), do: [{"GCM_INTERACTIVE", "never"} | env]

  @doc """
  Réécrit un flux `git fast-export` : dans les lignes `author`, `committer`
  et `tagger`, les emails de `emails` (casse ignorée) deviennent `noreply`.
  Le contenu des blocs `data` (messages de commit et de tag) est recopié
  tel quel. Renvoie `{flux, nombre de lignes modifiées}`.
  """
  @spec rewrite_stream(binary(), [String.t()], String.t()) :: {iodata(), non_neg_integer()}
  def rewrite_stream(stream, emails, noreply) do
    targets = MapSet.new(emails, &String.downcase/1)
    rewrite_lines(stream, targets, noreply, [], 0)
  end

  defp rewrite_lines(<<>>, _targets, _noreply, acc, n), do: {Enum.reverse(acc), n}

  defp rewrite_lines(stream, targets, noreply, acc, n) do
    {line, rest} =
      case :binary.split(stream, "\n") do
        [line, rest] -> {line, rest}
        [line] -> {line, <<>>}
      end

    case line do
      # Bloc de données : la longueur annoncée est recopiée sans analyse.
      "data " <> size ->
        size = String.to_integer(size)
        <<data::binary-size(^size), rest::binary>> = rest
        rewrite_lines(rest, targets, noreply, [data, "\n", line | acc], n)

      _ ->
        case rewrite_ident(line, targets, noreply) do
          ^line -> rewrite_lines(rest, targets, noreply, ["\n", line | acc], n)
          new -> rewrite_lines(rest, targets, noreply, ["\n", new | acc], n + 1)
        end
    end
  end

  # `author Nom <email> 1700000000 +0100`
  defp rewrite_ident(line, targets, noreply) do
    with [_, prefix, email, suffix] <-
           Regex.run(~r/\A((?:author|committer|tagger) [^<]*<)([^>]*)(>.*)\z/s, line),
         true <- MapSet.member?(targets, String.downcase(email)) do
      prefix <> noreply <> suffix
    else
      _ -> line
    end
  end

  # -- internes ---------------------------------------------------------

  # fast-export -> réécriture -> fast-import, dans la copie de travail.
  # (filter-branch lance plusieurs processus par commit : sous Windows, il
  # faut plus de 10 min pour quelques centaines de commits.)
  defp rewrite(work, emails, noreply) do
    export =
      ~w(fast-export --no-data --use-done-feature --signed-tags=strip --signed-commits=strip) ++
        ~w(--tag-of-filtered-object=rewrite --branches --tags)

    with {:ok, stream} <- git(export, work, [], stderr_to_stdout: false),
         {new, changed} when changed > 0 <- rewrite_stream(stream, emails, noreply),
         {:ok, _} <- git(~w(fast-import --force --quiet), work, [], input: new) do
      {:ok, true}
    else
      {_stream, 0} -> {:ok, false}
      {:error, out} -> {:error, :rewrite, out}
    end
  end

  defp push(notify, work, url, auth) do
    notify.(:push)

    case push_refs(work, url, auth) do
      :ok ->
        {:ok, :rewritten}

      # Jeton sans droit d'écriture (ex. : fine-grained en lecture seule) :
      # on retente avec le gestionnaire d'identifiants habituel de git.
      {:error, out} when auth != [] ->
        if auth_refused?(out) do
          case push_refs(work, url, []) do
            :ok -> {:ok, :rewritten}
            {:error, out} -> {:error, :push, out}
          end
        else
          {:error, :push, out}
        end

      {:error, out} ->
        {:error, :push, out}
    end
  end

  defp push_refs(work, url, auth) do
    with {:ok, _} <- git(["push", "--force", url, "--all"], work, auth),
         {:ok, _} <- git(["push", "--force", url, "--tags"], work, auth) do
      :ok
    end
  end

  defp auth_refused?(out),
    do: out =~ ~r/403|denied|Authentication failed|not allowed|Write access/i

  defp step(notify, name, fun) do
    notify.(name)

    case fun.() do
      {:ok, _} -> :ok
      {:error, out} -> {:error, name, out}
    end
  end

  defp git(args, dir \\ nil, extra_env \\ [], opts \\ []) do
    opts =
      [env: @git_env ++ extra_env, timeout: @timeout] ++
        if(dir, do: [cd: dir], else: []) ++ opts

    case Cmd.run("git", args, opts) do
      {out, 0} ->
        {:ok, out}

      {_out, :timeout} ->
        {:error, "git #{hd(args)} arrêté après #{div(@timeout, 60_000)} min#{timeout_hint(args)}"}

      {out, code} ->
        {:error, String.trim(out) |> fallback("git #{hd(args)} a échoué (#{inspect(code)})")}
    end
  end

  # Seules les commandes réseau peuvent attendre des identifiants.
  defp timeout_hint([cmd | _]) when cmd in ["clone", "push"],
    do: " (fenêtre d'identifiants cachée ou réseau figé ?)"

  defp timeout_hint(_args), do: ""

  defp fallback("", default), do: default
  defp fallback(text, _default), do: text
end
