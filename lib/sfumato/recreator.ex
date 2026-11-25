defmodule Sfumato.Recreator do
  @moduledoc """
  Recrée un dépôt GitHub pour effacer pour de bon les anciens commits.

  Réécrire l'historique ne suffit pas : GitHub continue de servir les
  anciens commits par leur SHA, et les `refs/pull/*` des PR les gardent en
  vie. Seule la suppression du dépôt les efface (s'il n'a pas de fork
  public, qui en garderait une copie). Pour ne rien perdre :

    1. `:inspect` : vérifications (droits, forks, nom de secours libre) ;
    2. `:backup` / `:rewrite` : sauvegarde complète (PR comprises) et
       réécriture des emails, wiki compris (voir `Sfumato.Rewriter`) ;
    3. `:rename` : l'ancien dépôt devient `<nom>-sfumato-old` ;
    4. `:create` : nouveau dépôt au nom d'origine, mêmes réglages ;
    5. `:push` : historique corrigé (branches et tags) ;
    6. `:migrate` : labels, milestones, issues (transférées, commentaires
       compris), PR (recréées si ouvertes, sinon archivées en issues
       fermées), releases et leurs fichiers, collaborateurs, wiki ;
    7. `:delete` : suppression de l'ancien dépôt, seulement si la
       migration des issues, PR et releases est complète ; sinon il reste
       en privé sous `<nom>-sfumato-old` ;
    8. `:verify` : les anciens SHA ne doivent plus répondre.

  Si la création ou le push échoue, tout est remis en état (nouveau dépôt
  supprimé, ancien renommé). Un rapport Markdown est écrit à côté de la
  sauvegarde : ce qui a été migré, ce qui reste à refaire à la main.

  Options : celles de `Sfumato.Rewriter.run/4` (`:backup_root` requis,
  `:notify`, `:auth_env`), plus :
    * `:remote_url` : fonction `id -> URL git` (défaut : GitHub) ;
    * `:old_shas` : anciens SHA à vérifier après coup ;
    * `:api` : module de l'API (défaut `Sfumato.GitHub.Client`) ;
    * `:pause` : ms entre deux créations de contenu (limite secondaire de
      GitHub, défaut 1000).
  """

  alias Sfumato.{Backups, Rewriter}
  alias Sfumato.GitHub.{Client, Repo}

  @suffix "-sfumato-old"
  # Limite de GitHub : 65 536 caractères par corps d'issue.
  @max_body 60_000
  @archive_label "pr-archivée"
  @verify_max 20

  @type step ::
          :inspect
          | :backup
          | :rewrite
          | :rename
          | :create
          | :push
          | :migrate
          | :delete
          | :verify
  @type report :: %{
          deleted: boolean(),
          old_repo: String.t(),
          report_path: String.t() | nil,
          problems: [String.t()],
          todo: [String.t()],
          counts: map()
        }

  @doc "Suffixe du nom donné à l'ancien dépôt pendant la recréation."
  @spec suffix() :: String.t()
  def suffix, do: @suffix

  @doc """
  Recrée `repo` en remplaçant `emails` par `noreply` (étapes et options :
  voir le moduledoc). `{:ok, rapport}` dès que le nouveau dépôt existe, même
  si l'ancien a été conservé (`deleted: false`) ; `{:error, étape, message}`
  si elle échoue avant la migration (le message dit si la remise en état a
  réussi).
  """
  @spec run(String.t(), [String.t()], String.t(), keyword()) ::
          {:ok, report()} | {:error, step(), String.t()}
  def run(repo, emails, noreply, opts) do
    notify = Keyword.get(opts, :notify, fn _step -> :ok end)
    remote_url = Keyword.get(opts, :remote_url, &Repo.remote_url/1)

    ctx = %{
      api: Keyword.get(opts, :api, Client),
      notify: notify,
      remote_url: remote_url,
      backup_root: Keyword.fetch!(opts, :backup_root),
      auth: Rewriter.auth_env(opts),
      pause: Keyword.get(opts, :pause, 1_000),
      old_shas: Keyword.get(opts, :old_shas, [])
    }

    rewrite_opts = fn id ->
      Keyword.take(opts, [:backup_root, :auth_env]) ++
        [notify: notify, remote_url: remote_url.(id)]
    end

    notify.(:inspect)

    with {:ok, info} <- inspect_repo(ctx, repo) do
      repo = info["full_name"]

      Rewriter.with_rewritten(repo, emails, noreply, rewrite_opts.(repo), fn work, _changed? ->
        with_wiki(info, emails, noreply, rewrite_opts, fn wiki ->
          recreate(ctx, info, work, wiki)
        end)
      end)
    end
  end

  # Le wiki est un dépôt git à part, supprimé avec le dépôt : on le
  # sauvegarde et le réécrit aussi. Un wiki activé mais jamais créé
  # n'existe pas côté git.
  defp with_wiki(%{"has_wiki" => true, "full_name" => repo}, emails, noreply, opts, fun) do
    id = repo <> ".wiki"

    case Rewriter.with_rewritten(id, emails, noreply, opts.(id), fn work, _changed? ->
           {:done, fun.({:ok, work})}
         end) do
      {:done, result} ->
        result

      {:error, _step, out} ->
        if out =~ ~r/not found|does not exist|not appear to be a git/i,
          do: fun.(nil),
          else: fun.({:error, out})
    end
  end

  defp with_wiki(_info, _emails, _noreply, _opts, fun), do: fun.(nil)

  # -- 1. vérifications -------------------------------------------------------

  defp inspect_repo(ctx, repo) do
    with {:ok, info} <- fetch(ctx, "/repos/#{repo}", :inspect),
         :ok <-
           check(
             get_in(info, ["permissions", "admin"]) != false,
             "droits d'administration requis"
           ),
         :ok <-
           check(
             info["fork"] != true,
             "c'est un fork : ses commits vivent aussi dans le réseau du dépôt parent, " <>
               "seul le support GitHub peut les purger"
           ),
         :ok <- check_forks(info),
         :ok <- old_name_free(ctx, info) do
      {:ok, info}
    end
  end

  # Les forks d'un dépôt privé disparaissent avec lui ; ceux d'un dépôt
  # public survivent et gardent les anciens commits.
  defp check_forks(%{"private" => true}), do: :ok

  defp check_forks(info) do
    case info["forks_count"] || 0 do
      0 ->
        :ok

      n ->
        {:error, :inspect,
         "#{n} fork(s) public(s) gardent une copie des anciens commits : recréer le " <>
           "dépôt ne les effacerait pas. Demande aux propriétaires de supprimer leur " <>
           "fork, ou passe par le support GitHub"}
    end
  end

  defp old_name_free(ctx, info) do
    old = old_repo(info)

    case ctx.api.get("/repos/#{old}") do
      {:error, :not_found} ->
        :ok

      {:ok, _} ->
        {:error, :inspect,
         "#{old} existe déjà (recréation précédente interrompue ?) : vérifie-le, " <>
           "supprime-le ou renomme-le, puis relance"}

      {:error, reason} ->
        {:error, :inspect, "#{old} : #{describe(reason)}"}
    end
  end

  defp old_repo(info), do: "#{info["owner"]["login"]}/#{info["name"]}#{@suffix}"

  # -- 3 à 5. renommage, création, push ---------------------------------------

  defp recreate(ctx, info, work, wiki) do
    repo = info["full_name"]
    old = old_repo(info)
    ctx.notify.(:rename)

    with :ok <- set_archived(ctx, repo, info, false),
         :ok <- write_step(ctx.api.patch("/repos/#{repo}", %{name: info["name"] <> @suffix})) do
      case create_and_push(ctx, info, work) do
        {:ok, new} ->
          finish(ctx, info, old, new, wiki)

        {:error, step, message} ->
          {:error, step, message <> rollback(ctx, info, old)}
      end
    else
      {:error, message} ->
        set_archived(ctx, repo, info, true)
        {:error, :rename, message}
    end
  end

  # Les dépôts archivés sont en lecture seule : on les désarchive le temps
  # de la recréation.
  defp set_archived(ctx, repo, %{"archived" => true}, value),
    do: write_step(ctx.api.patch("/repos/#{repo}", %{archived: value}))

  defp set_archived(_ctx, _repo, _info, _value), do: :ok

  defp create_and_push(ctx, info, work) do
    repo = info["full_name"]
    ctx.notify.(:create)

    with {:ok, new} <- create(ctx, info) do
      ctx.notify.(:push)

      case Rewriter.push(work, ctx.remote_url.(repo), ctx.auth) do
        :ok ->
          {:ok, new}

        {:error, out} ->
          # Le nouveau dépôt, vide ou incomplet, n'a rien d'utile.
          _ = ctx.api.delete("/repos/#{repo}")
          {:error, :push, out}
      end
    end
  end

  @create_fields ~w(description homepage private has_issues has_projects has_wiki
                    has_discussions allow_squash_merge allow_merge_commit allow_rebase_merge
                    allow_auto_merge delete_branch_on_merge allow_update_branch is_template)

  defp create(ctx, info, attempt \\ 1) do
    body =
      info
      |> Map.take(@create_fields)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
      |> Map.put("name", info["name"])

    path =
      if get_in(info, ["owner", "type"]) == "Organization",
        do: "/orgs/#{info["owner"]["login"]}/repos",
        else: "/user/repos"

    case ctx.api.post(path, body) do
      {:ok, new} ->
        {:ok, new}

      # Le renommage met parfois un instant à libérer le nom.
      {:error, {:http, 422, _}} when attempt < 3 ->
        Process.sleep(2 * ctx.pause)
        create(ctx, info, attempt + 1)

      {:error, reason} ->
        {:error, :create, describe(reason)}
    end
  end

  defp rollback(ctx, info, old) do
    with :ok <- write_step(ctx.api.patch("/repos/#{old}", %{name: info["name"]})),
         :ok <- set_archived(ctx, info["full_name"], info, true) do
      " (rien n'a été perdu : l'ancien dépôt a repris son nom)"
    else
      {:error, message} ->
        " (ATTENTION : l'ancien dépôt est resté sous le nom #{old} : " <>
          "renomme-le à la main dans Settings ; #{message})"
    end
  end

  # -- 6 à 8. migration, suppression, vérification ----------------------------

  defp finish(ctx, info, old, new, wiki) do
    repo = info["full_name"]
    ctx.notify.(:migrate)

    r =
      %{problems: [], todo: [], blocking: false, counts: %{}}
      |> configure(ctx, info)
      |> labels(ctx, old, repo)
      |> milestones(ctx, old, repo)
      |> issues_and_pulls(ctx, info, old, new)
      |> releases(ctx, old, repo)
      |> collaborators(ctx, info, old, repo)
      |> teams(ctx, info, old, repo)
      |> push_wiki(ctx, repo, wiki)
      |> manual_todo(ctx, info, old)

    r =
      case set_archived(ctx, repo, info, true) do
        :ok -> r
        {:error, message} -> problem(r, "archivage du nouveau dépôt : #{message}")
      end

    ctx.notify.(:delete)
    {deleted, r} = delete_old(r, ctx, old)

    ctx.notify.(:verify)
    r = verify(r, ctx, repo, old, deleted)

    report = %{
      deleted: deleted,
      old_repo: old,
      report_path: nil,
      problems: Enum.reverse(r.problems),
      todo: Enum.reverse(r.todo),
      counts: r.counts
    }

    {:ok, %{report | report_path: write_report(ctx, repo, report)}}
  end

  defp configure(r, ctx, info) do
    repo = info["full_name"]

    r =
      if branch = info["default_branch"] do
        case ctx.api.patch("/repos/#{repo}", %{default_branch: branch}) do
          {:ok, _} -> r
          {:error, reason} -> problem(r, "branche par défaut #{branch} : #{describe(reason)}")
        end
      else
        r
      end

    case info["topics"] do
      [_ | _] = topics ->
        case ctx.api.put("/repos/#{repo}/topics", %{names: topics}) do
          {:ok, _} -> r
          {:error, reason} -> problem(r, "topics : #{describe(reason)}")
        end

      _ ->
        r
    end
  end

  defp labels(r, ctx, old, repo) do
    with_list(r, ctx, "/repos/#{old}/labels", [], "labels", false, fn r, labels ->
      Enum.reduce(labels, r, fn label, r ->
        fields = compact(%{color: label["color"], description: label["description"]})

        result =
          case ctx.api.post("/repos/#{repo}/labels", Map.put(fields, :name, label["name"])) do
            # Label par défaut déjà présent : on aligne sa couleur.
            {:error, {:http, 422, _}} ->
              ctx.api.patch("/repos/#{repo}/labels/#{encode(label["name"])}", fields)

            other ->
              other
          end

        count(r, result, :labels, "label #{label["name"]}", false)
      end)
    end)
  end

  defp milestones(r, ctx, old, repo) do
    with_list(r, ctx, "/repos/#{old}/milestones", [state: "all"], "milestones", false, fn r,
                                                                                          list ->
      Enum.reduce(list, r, fn m, r ->
        body =
          compact(%{
            title: m["title"],
            state: m["state"],
            description: m["description"],
            due_on: m["due_on"]
          })

        count(
          r,
          ctx.api.post("/repos/#{repo}/milestones", body),
          :milestones,
          "milestone #{m["title"]}",
          false
        )
      end)
    end)
  end

  # Issues et PR partagent la numérotation : on les traite dans l'ordre
  # d'origine pour qu'elle reste proche.
  defp issues_and_pulls(r, ctx, info, old, new) do
    repo = info["full_name"]

    with {:ok, issues} <- list(ctx, "/repos/#{old}/issues", state: "all"),
         {:ok, pulls} <- list(ctx, "/repos/#{old}/pulls", state: "all") do
      pulls = Map.new(pulls, &{&1["number"], &1})

      # Les PR archivées sont des issues : il faut les issues activées le
      # temps de la migration (et l'archive reste consultable ensuite).
      r =
        if map_size(pulls) > 0 do
          r =
            if info["has_issues"] == false do
              case ctx.api.patch("/repos/#{repo}", %{has_issues: true}) do
                {:ok, _} ->
                  todo(r, "Issues activées sur le nouveau dépôt pour garder l'archive des PR.")

                {:error, reason} ->
                  problem(r, "activation des issues : #{describe(reason)}")
              end
            else
              r
            end

          ensure_archive_label(r, ctx, repo)
        else
          r
        end

      issues
      |> Enum.sort_by(& &1["number"])
      |> Enum.reduce(r, fn issue, r ->
        r =
          case pulls[issue["number"]] do
            nil -> transfer_issue(r, ctx, issue, new)
            pull -> migrate_pull(r, ctx, info, old, pull)
          end

        Process.sleep(ctx.pause)
        r
      end)
    else
      {:error, message} -> blocking(r, "issues et PR non migrées : #{message}")
    end
  end

  @transfer """
  mutation($issue: ID!, $repo: ID!) {
    transferIssue(input: {issueId: $issue, repositoryId: $repo}) { issue { number } }
  }
  """

  defp transfer_issue(r, ctx, issue, new) do
    result = ctx.api.graphql(@transfer, %{issue: issue["node_id"], repo: new["node_id"]})
    count(r, result, :issues, "issue ##{issue["number"]} non transférée", true)
  end

  defp ensure_archive_label(r, ctx, repo) do
    body = %{
      name: @archive_label,
      color: "ededed",
      description: "PR de l'ancien dépôt, archivée par sfumato"
    }

    case ctx.api.post("/repos/#{repo}/labels", body) do
      {:ok, _} -> r
      {:error, {:http, 422, _}} -> r
      {:error, reason} -> problem(r, "label #{@archive_label} : #{describe(reason)}")
    end
  end

  # PR ouverte depuis une branche du dépôt : recréée telle quelle (la
  # branche a été poussée). Sinon : archivée en issue fermée.
  defp migrate_pull(r, ctx, info, old, pull) do
    repo = info["full_name"]
    n = pull["number"]

    with {:ok, comments} <- list(ctx, "/repos/#{old}/issues/#{n}/comments", []),
         {:ok, reviews} <- list(ctx, "/repos/#{old}/pulls/#{n}/comments", []) do
      body = pr_archive_body(pull, comments, reviews)

      reopened =
        if pull["state"] == "open" and get_in(pull, ["head", "repo", "id"]) == info["id"] do
          ctx.api.post("/repos/#{repo}/pulls", %{
            title: pull["title"],
            head: pull["head"]["ref"],
            base: pull["base"]["ref"],
            body: body,
            draft: pull["draft"] == true
          })
        end

      case reopened do
        {:ok, _} -> bump(r, :pulls_reopened)
        _ -> archive_pull(r, ctx, repo, pull, body)
      end
    else
      {:error, message} -> blocking(r, "PR ##{n} : commentaires illisibles (#{message})")
    end
  end

  defp archive_pull(r, ctx, repo, pull, body) do
    n = pull["number"]

    issue =
      ctx.api.post("/repos/#{repo}/issues", %{
        title: "[PR ##{n}] #{pull["title"]}",
        body: body,
        labels: [@archive_label]
      })

    with {:ok, %{"number" => new_n}} <- issue,
         {:ok, _} <-
           ctx.api.patch("/repos/#{repo}/issues/#{new_n}", %{
             state: "closed",
             state_reason: if(pull["merged_at"], do: "completed", else: "not_planned")
           }) do
      bump(r, :pulls_archived)
    else
      {:ok, _} -> bump(r, :pulls_archived)
      {:error, reason} -> blocking(r, "PR ##{n} non archivée : #{describe(reason)}")
    end
  end

  @doc """
  Corps de l'issue qui archive une PR : en-tête (auteur, état, branches,
  dates), description d'origine, puis la discussion et les commentaires de
  revue. Tronqué sous la limite de GitHub.
  """
  @spec pr_archive_body(map(), [map()], [map()]) :: String.t()
  def pr_archive_body(pull, comments, review_comments) do
    state =
      cond do
        pull["merged_at"] -> "fusionnée le #{day(pull["merged_at"])}"
        pull["state"] == "closed" -> "fermée le #{day(pull["closed_at"])}"
        true -> "ouverte"
      end

    header =
      "> PR ##{pull["number"]} de l'ancien dépôt, archivée par sfumato lors de sa " <>
        "recréation (les commits de la PR ne sont pas conservés).\n" <>
        "> Auteur : @#{get_in(pull, ["user", "login"])} · #{state} · " <>
        "`#{get_in(pull, ["head", "label"])}` → `#{get_in(pull, ["base", "ref"])}` · " <>
        "créée le #{day(pull["created_at"])}"

    discussion =
      (Enum.map(comments, &{&1["created_at"], &1, nil}) ++
         Enum.map(review_comments, &{&1["created_at"], &1, &1["path"]}))
      |> Enum.sort_by(&(elem(&1, 0) || ""))
      |> Enum.map(fn {_date, c, path} ->
        where = if path, do: " sur `#{path}`", else: ""
        "**@#{get_in(c, ["user", "login"])}**#{where} (#{day(c["created_at"])}) :\n\n#{c["body"]}"
      end)

    body =
      [header, pull["body"] || "_Pas de description._"] ++
        if(discussion == [], do: [], else: ["---\n### Discussion" | discussion])

    body = body |> Enum.join("\n\n") |> silence_mentions()

    if String.length(body) > @max_body,
      do: String.slice(body, 0, @max_body) <> "\n\n_(tronqué : voir la sauvegarde locale)_",
      else: body
  end

  @doc """
  Neutralise les mentions (`@pseudo`, `@orga/équipe`) : recopiées telles
  quelles dans le nouveau dépôt, chacune enverrait une notification (souvent
  un email) à la personne citée. Un espace sans chasse après `@` garde le
  texte lisible sans créer de mention. Les adresses email ne sont pas
  touchées.
  """
  @spec silence_mentions(String.t() | nil) :: String.t() | nil
  def silence_mentions(nil), do: nil

  def silence_mentions(text),
    do: Regex.replace(~r/(^|[^\w`\/])@(?=[A-Za-z0-9])/u, text, "\\1@\u200B")

  defp releases(r, ctx, old, repo) do
    with_list(r, ctx, "/repos/#{old}/releases", [], "releases", true, fn r, list ->
      # L'API liste les plus récentes d'abord : on recrée dans l'ordre.
      list
      |> Enum.reverse()
      |> Enum.reduce(r, fn rel, r ->
        body =
          compact(%{
            tag_name: rel["tag_name"],
            name: rel["name"],
            body: silence_mentions(rel["body"]),
            draft: rel["draft"],
            prerelease: rel["prerelease"],
            # Un ancien SHA n'existe plus ; une branche, si.
            target_commitish: branch_target(rel["target_commitish"])
          })

        case ctx.api.post("/repos/#{repo}/releases", body) do
          {:ok, created} ->
            Process.sleep(ctx.pause)
            r |> bump(:releases) |> assets(ctx, old, rel, created)

          {:error, reason} ->
            blocking(r, "release #{rel["tag_name"]} : #{describe(reason)}")
        end
      end)
    end)
  end

  defp branch_target(target) when is_binary(target) do
    if target =~ ~r/^[0-9a-f]{40}$/, do: nil, else: target
  end

  defp branch_target(_), do: nil

  defp assets(r, ctx, old, rel, created) do
    Enum.reduce(rel["assets"] || [], r, fn asset, r ->
      result =
        with {:ok, content} <- ctx.api.download_asset(old, asset["id"]) do
          ctx.api.upload_asset(
            created["upload_url"],
            asset["name"],
            content,
            asset["content_type"]
          )
        end

      count(r, result, :assets, "fichier #{asset["name"]} (#{rel["tag_name"]})", true)
    end)
  end

  @permissions %{"read" => "pull", "write" => "push"}

  defp collaborators(r, ctx, info, old, repo) do
    owner = String.downcase(info["owner"]["login"])

    with_list(
      r,
      ctx,
      "/repos/#{old}/collaborators",
      [affiliation: "direct"],
      "collaborateurs",
      false,
      fn r, list ->
        list
        |> Enum.reject(&(String.downcase(&1["login"]) == owner))
        |> Enum.reduce(r, fn c, r ->
          role = c["role_name"] || "write"
          permission = Map.get(@permissions, role, role)

          result =
            ctx.api.put("/repos/#{repo}/collaborators/#{c["login"]}", %{permission: permission})

          count(r, result, :collaborators, "invitation de @#{c["login"]}", false)
        end)
      end
    )
  end

  # Dépôt d'organisation : les équipes perdraient leur accès au nouveau
  # dépôt. Permissions de l'API : pull, triage, push, maintain, admin.
  defp teams(r, ctx, %{"owner" => %{"type" => "Organization", "login" => org}}, old, repo) do
    with_list(r, ctx, "/repos/#{old}/teams", [], "équipes", false, fn r, list ->
      Enum.reduce(list, r, fn t, r ->
        result =
          ctx.api.put("/orgs/#{org}/teams/#{t["slug"]}/repos/#{repo}", %{
            permission: t["permission"] || "pull"
          })

        count(r, result, :teams, "accès de l'équipe #{t["slug"]}", false)
      end)
    end)
  end

  defp teams(r, _ctx, _info, _old, _repo), do: r

  defp push_wiki(r, _ctx, _repo, nil), do: r

  defp push_wiki(r, _ctx, _repo, {:error, out}),
    do: problem(r, "wiki non traité (réécriture impossible : #{last_line(out)})")

  defp push_wiki(r, ctx, repo, {:ok, work}) do
    url = ctx.remote_url.(repo <> ".wiki")

    case Rewriter.push(work, url, ctx.auth) do
      :ok ->
        bump(r, :wiki)

      # GitHub ne crée le dépôt git du wiki qu'à la première page.
      {:error, _out} ->
        kept = Path.join(ctx.backup_root, Backups.backup_name(repo <> ".wiki-corrige"))
        File.rm_rf(kept)
        File.cp_r(work, kept)

        todo(
          r,
          "Wiki : GitHub ne crée son dépôt qu'à la première page. Crée une page " <>
            "dans l'onglet Wiki du nouveau dépôt, puis lance :\n" <>
            "    git -C \"#{kept}\" push --force --all #{url}"
        )
    end
  end

  defp manual_todo(r, ctx, info, old) do
    hooks =
      case ctx.api.get_all("/repos/#{old}/hooks", [], []) do
        {:ok, [_ | _] = hooks, _} -> ["#{length(hooks)} webhook(s) (secrets non lisibles)"]
        _ -> []
      end

    items =
      hooks ++
        if(info["has_pages"], do: ["GitHub Pages"], else: []) ++
        if(info["has_discussions"], do: ["Discussions (non migrées)"], else: []) ++
        [
          "protections de branches et rulesets",
          "secrets et variables Actions, environnements",
          "clés de déploiement, intégrations et applications"
        ]

    stars = info["stargazers_count"] || 0

    r =
      if stars > 0,
        do:
          todo(
            r,
            "#{stars} étoile(s) et les watchers sont perdus (non transférables)."
          ),
        else: r

    todo(r, "À reconfigurer si tu les utilisais : " <> Enum.join(items, ", ") <> ".")
  end

  defp delete_old(%{blocking: true} = r, ctx, old) do
    r = problem(r, "migration incomplète : ancien dépôt conservé sous #{old}")
    {false, make_private(r, ctx, old)}
  end

  defp delete_old(r, ctx, old) do
    case ctx.api.delete("/repos/#{old}") do
      {:ok, _} ->
        {true, r}

      {:error, reason} ->
        r =
          problem(
            r,
            "suppression de #{old} refusée (#{describe(reason)}) : il faut le droit " <>
              "delete_repo (gh auth refresh -h github.com -s delete_repo), ou supprime-le " <>
              "dans Settings > Danger Zone"
          )

        {false, make_private(r, ctx, old)}
    end
  end

  # En attendant sa suppression, l'ancien dépôt ne doit plus être public.
  defp make_private(r, ctx, old) do
    case ctx.api.patch("/repos/#{old}", %{private: true}) do
      {:ok, _} -> todo(r, "#{old} est passé en privé : supprime-le une fois vérifié.")
      {:error, reason} -> problem(r, "#{old} toujours public : #{describe(reason)}")
    end
  end

  defp verify(r, _ctx, _repo, _old, false), do: r

  defp verify(r, ctx, repo, old, true) do
    r =
      case ctx.api.get("/repos/#{old}") do
        {:error, :not_found} -> r
        _ -> problem(r, "#{old} répond encore après suppression")
      end

    ctx.old_shas
    |> Enum.uniq()
    |> Enum.take(@verify_max)
    |> Enum.reduce(r, fn sha, r ->
      case ctx.api.get("/repos/#{repo}/commits/#{sha}") do
        {:ok, _} -> problem(r, "ancien commit #{String.slice(sha, 0, 7)} encore servi")
        _ -> bump(r, :verified)
      end
    end)
  end

  # -- rapport ----------------------------------------------------------------

  defp write_report(ctx, repo, report) do
    path =
      Path.join(
        ctx.backup_root,
        Backups.backup_name(repo) |> String.replace_suffix(".git", "-recreation.md")
      )

    c = report.counts

    lines =
      [
        "# Recréation de #{repo}",
        "",
        if(report.deleted,
          do: "Ancien dépôt supprimé : les anciens commits ne sont plus servis par GitHub.",
          else: "Ancien dépôt **conservé** sous `#{report.old_repo}` (voir les problèmes)."
        ),
        "",
        "## Migré",
        "",
        "- issues transférées : #{c[:issues] || 0}",
        "- PR recréées : #{c[:pulls_reopened] || 0}, archivées en issues : #{c[:pulls_archived] || 0}",
        "- releases : #{c[:releases] || 0} (fichiers : #{c[:assets] || 0})",
        "- labels : #{c[:labels] || 0}, milestones : #{c[:milestones] || 0}",
        "- collaborateurs réinvités : #{c[:collaborators] || 0}",
        "- équipes réattribuées : #{c[:teams] || 0}",
        "- wiki : #{if c[:wiki], do: "oui", else: "non"}",
        "- anciens SHA vérifiés introuvables : #{c[:verified] || 0}",
        "",
        "La sauvegarde complète (PR comprises) est dans `#{ctx.backup_root}`."
      ] ++
        section("Problèmes", report.problems) ++ section("À faire", report.todo)

    case File.write(path, Enum.join(lines, "\n") <> "\n") do
      :ok -> path
      {:error, _} -> nil
    end
  end

  defp section(_title, []), do: []
  defp section(title, items), do: ["", "## #{title}", "" | Enum.map(items, &"- #{&1}")]

  # -- utilitaires ------------------------------------------------------------

  defp fetch(ctx, path, step) do
    case ctx.api.get(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, step, describe(reason)}
    end
  end

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, :inspect, message}

  defp write_step({:ok, _}), do: :ok
  defp write_step({:error, reason}), do: {:error, describe(reason)}

  # Liste complète ; une fonctionnalité désactivée (issues, wiki…) répond
  # 404 ou 410 : liste vide.
  defp list(ctx, path, params) do
    case ctx.api.get_all(path, params, max_pages: 50) do
      {:ok, items, true} -> {:ok, items}
      {:ok, items, false} -> {:error, "liste tronquée à #{length(items)} éléments"}
      {:error, gone} when gone in [:not_found, {:http, 410}] -> {:ok, []}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp with_list(r, ctx, path, params, label, blocking?, fun) do
    case list(ctx, path, params) do
      {:ok, items} ->
        fun.(r, items)

      {:error, message} ->
        if blocking?,
          do: blocking(r, "#{label} non migré(e)s : #{message}"),
          else: problem(r, "#{label} non migré(e)s : #{message}")
    end
  end

  defp count(r, {:ok, _}, key, _label, _blocking?), do: bump(r, key)

  defp count(r, {:error, reason}, _key, label, true),
    do: blocking(r, "#{label} : #{describe(reason)}")

  defp count(r, {:error, reason}, _key, label, false),
    do: problem(r, "#{label} : #{describe(reason)}")

  defp bump(r, key), do: %{r | counts: Map.update(r.counts, key, 1, &(&1 + 1))}
  defp problem(r, text), do: %{r | problems: [text | r.problems]}
  defp blocking(r, text), do: %{problem(r, text) | blocking: true}
  defp todo(r, text), do: %{r | todo: [text | r.todo]}

  defp compact(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
  defp encode(name), do: URI.encode(name, &URI.char_unreserved?/1)
  defp day(nil), do: "?"
  defp day(date), do: String.slice(date, 0, 10)
  defp last_line(out), do: out |> String.split("\n", trim: true) |> List.last("")
  defp describe(reason), do: Client.describe_error(reason)
end
