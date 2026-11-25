defmodule Sfumato.TUI.App do
  @moduledoc """
  TUI principal (runtime callback d'ExRatatui).

  Écrans (`state.screen`) :

    * `:home` (saisie du pseudo), `:login` (connexion via `gh`) ;
    * `:scanning`, puis la navigation `:results` (fuites) -> `:repos`
      (dépôts de la fuite) -> `:commits` (commits du dépôt), et `:coverage` ;
    * correction (`c`) ou recréation (`r`) : `:fix_select` (choix des
      dépôts) -> `:fix_confirm` (saisie du login) -> `:fixing`.

  Entrée descend d'un niveau, Esc remonte. Tout ce qui est lent (scan, appels
  API, correction, `gh`) tourne hors du processus TUI et renvoie son
  résultat par message (`handle_info/2`).
  """

  use ExRatatui.App

  alias ExRatatui.{Event, Layout, Style}
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Widgets.{Block, Paragraph, TextInput}
  # Alias renommé pour ne pas masquer le module List d'Elixir.
  alias ExRatatui.Widgets.List, as: ListWidget
  alias Sfumato.{Backups, Recreator, Remediation, Rewriter, Scanner}
  alias Sfumato.GitHub.Client
  alias Sfumato.TUI.{GhLogin, WinConsole}

  @highlight %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
  @dim %Style{fg: :dark_gray}
  @nav_screens [:results, :repos, :commits]

  # -- cycle de vie -----------------------------------------------------------

  @impl true
  def mount(_opts) do
    # Le terminal est déjà initialisé ici, mais la boucle d'événements pas
    # encore : on corrige la console Windows juste après, via handle_info.
    send(self(), :fix_console)

    {:ok,
     %{
       screen: :home,
       # L'état du TextInput est créé ici, jamais dans render/2.
       input: ExRatatui.text_input_new(),
       user: nil,
       findings: [],
       # Index sélectionné à chaque niveau de navigation.
       selected: 0,
       repo_selected: 0,
       commit_selected: 0,
       # Profil GitHub de la cible (id, login), pour l'adresse noreply.
       profile: nil,
       # Message ponctuel affiché en pied de page (effacé à la touche suivante).
       notice: nil,
       # Correction automatique en cours de préparation ou d'exécution.
       fix: nil,
       # Ce que le dernier scan a vérifié (écran Couverture).
       coverage: [],
       # Dépôts d'orga où l'utilisateur est admin (clonés par le scan) :
       # traités comme les siens.
       managed: MapSet.new(),
       # Connexion GitHub : :unknown (vérification en cours), nil (aucun
       # jeton) ou %{source: :gh | :env, login: login | nil}.
       auth: :unknown,
       # gh auth login en cours : %{port, output, code, url}.
       login: nil,
       error: nil
     }}
  end

  @impl true
  def render(state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}

    [header, body, footer] =
      Layout.split(area, :vertical, [{:length, 3}, {:min, 0}, {:length, 1}])

    [
      {header_widget(state), header},
      {footer_widget(state), footer}
      | body_widgets(state, body)
    ]
  end

  # -- événements clavier -----------------------------------------------------

  @impl true
  def handle_event(%Event.Key{kind: "press"} = key, state) do
    key = normalize_key(key)
    state = %{state | notice: nil}

    cond do
      # Quitter en plein push forcé laisserait un dépôt à moitié traité :
      # pendant la correction, seul Esc (arrêt propre) est accepté.
      fixing?(state) and quit_combo?(key) -> {:noreply, state}
      # Arrête gh avant de quitter, sinon il attendrait 15 min en fond.
      quit_combo?(key) -> {:stop, cancel_login(state)}
      true -> on_key(state.screen, key, state)
    end
  end

  # Windows envoie aussi les "release" : on les ignore, comme le reste.
  def handle_event(_event, state), do: {:noreply, state}

  # Garde-fou : si la console reste en mode VT malgré WinConsole,
  # Backspace arrive en DEL/BS brut au lieu de "backspace".
  defp normalize_key(%Event.Key{code: code} = key) when code in ["\d", "\b"],
    do: %{key | code: "backspace"}

  defp normalize_key(key), do: key

  defp quit_combo?(%Event.Key{code: "c", modifiers: mods}), do: "ctrl" in List.wrap(mods)
  defp quit_combo?(_), do: false

  defp fixing?(%{fix: %{running: true}}), do: true
  defp fixing?(_), do: false

  defp type(state, code) do
    :ok = ExRatatui.text_input_handle_key(state.input, code)
    state
  end

  # -- connexion GitHub (gh) --------------------------------------------------

  # `mode` : :login (connexion) ou :delete_repo (ajout du droit de
  # suppression). `return` : écran où revenir ensuite.
  defp start_login(state, mode \\ :login, return \\ :home) do
    case GhLogin.start(mode) do
      {:ok, port} ->
        login = %{
          port: port,
          output: "",
          code: nil,
          url: nil,
          mode: mode,
          return: return,
          failed: nil
        }

        %{state | screen: :login, login: login}

      {:error, :gh_missing} ->
        %{
          state
          | notice:
              {:error,
               "CLI GitHub introuvable : winget install GitHub.cli (ou définis GITHUB_TOKEN)."}
        }
    end
  end

  defp cancel_login(%{login: %{port: port, return: return}} = state) do
    if port, do: GhLogin.stop(port)
    %{state | screen: return, login: nil}
  end

  defp cancel_login(state), do: %{state | screen: :home, login: nil}

  # Vérifie la connexion hors du processus TUI (appel à gh et à l'API).
  defp check_auth do
    parent = self()

    Task.start(fn ->
      source = Client.token_source()
      login = if source, do: Client.authenticated_login()
      send(parent, {:auth_status, source && %{source: source, login: login}})
    end)
  end

  # La recréation supprime l'ancien dépôt : il faut le droit delete_repo.
  defp check_scopes(%{fix: fix} = state) do
    parent = self()
    Task.start(fn -> send(parent, {:scopes, Client.scopes()}) end)
    %{state | fix: %{fix | scope: :checking}}
  end

  defp scope_status({:ok, scopes}) when is_list(scopes),
    do: if("delete_repo" in scopes, do: :ok, else: :missing)

  defp scope_status({:ok, :unknown}), do: :unknown
  defp scope_status({:error, reason}), do: {:error, Client.describe_error(reason)}

  # -- touches par écran ------------------------------------------------------

  # Accueil. Tab : laissée passer par VS Code (contrairement à Ctrl+G) et
  # inutile dans la saisie du pseudo.
  defp on_key(:home, %Event.Key{code: "tab"}, state), do: {:noreply, start_login(state)}

  defp on_key(:home, %Event.Key{code: "esc"}, state), do: {:stop, state}
  defp on_key(:home, %Event.Key{code: "enter"}, state), do: start_scan(state)

  defp on_key(:home, %Event.Key{code: code}, state), do: {:noreply, type(state, code)}

  # Connexion GitHub en cours : Esc annule, o rouvre le navigateur.
  defp on_key(:login, %Event.Key{code: "esc"}, state), do: {:noreply, cancel_login(state)}

  defp on_key(:login, %Event.Key{code: "o"}, %{login: %{url: url}} = state) when is_binary(url) do
    open_url(url)
    {:noreply, state}
  end

  defp on_key(:login, _key, state), do: {:noreply, state}

  # Scan en cours : Esc annule (le résultat tardif sera ignoré).
  defp on_key(:scanning, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :home, user: nil}}

  defp on_key(:scanning, _key, state), do: {:noreply, state}

  # Choix des dépôts à corriger : tous cochés au départ.
  defp on_key(:fix_select, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :results, fix: nil}}

  defp on_key(:fix_select, %Event.Key{code: code}, %{fix: fix} = state)
       when code in ["up", "k", "down", "j"] do
    delta = if code in ["up", "k"], do: -1, else: 1
    cursor = (fix.cursor + delta) |> min(length(fix.all_repos) - 1) |> max(0)
    {:noreply, %{state | fix: %{fix | cursor: cursor}}}
  end

  # Liste encore vide (vérification de la visibilité en cours).
  defp on_key(:fix_select, %Event.Key{code: code}, %{fix: %{all_repos: []}} = state)
       when code != "esc",
       do: {:noreply, state}

  defp on_key(:fix_select, %Event.Key{code: " "}, %{fix: fix} = state) do
    repo = Enum.at(fix.all_repos, fix.cursor)
    {:noreply, %{state | fix: %{fix | chosen: toggle(fix.chosen, repo)}}}
  end

  defp on_key(:fix_select, %Event.Key{code: "a"}, %{fix: fix} = state) do
    chosen =
      if MapSet.size(fix.chosen) == length(fix.all_repos),
        do: MapSet.new(),
        else: MapSet.new(fix.all_repos)

    {:noreply, %{state | fix: %{fix | chosen: chosen}}}
  end

  defp on_key(:fix_select, %Event.Key{code: "enter"}, state), do: {:noreply, select_repos(state)}

  # Confirmation de la correction : saisie du pseudo (avant les touches
  # communes, sinon q/j/k/m ne pourraient pas être tapés).
  defp on_key(:fix_confirm, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :fix_select}}

  defp on_key(:fix_confirm, %Event.Key{code: "enter"}, state), do: {:noreply, confirm_fix(state)}

  # Texte long (avertissements) sur un petit terminal : ↑/↓ le font défiler.
  defp on_key(:fix_confirm, %Event.Key{code: code}, %{fix: fix} = state)
       when code in ["up", "down", "page_up", "page_down"] do
    delta = %{"up" => -1, "down" => 1, "page_up" => -10, "page_down" => 10}[code]
    {:noreply, %{state | fix: %{fix | scroll: max(fix.scroll + delta, 0)}}}
  end

  defp on_key(:fix_confirm, %Event.Key{code: "tab"}, %{fix: %{mode: :recreate}} = state),
    do: {:noreply, start_login(state, :delete_repo, :fix_confirm)}

  defp on_key(:fix_confirm, %Event.Key{code: code}, state) do
    :ok = ExRatatui.text_input_handle_key(state.fix.confirm, code)
    {:noreply, state}
  end

  # Correction en cours : Esc demande l'arrêt après le dépôt en cours.
  defp on_key(:fixing, %Event.Key{code: "esc"}, %{fix: %{running: true} = fix} = state) do
    send(fix.task, :stop)
    {:noreply, %{state | fix: %{fix | stopping: true}}}
  end

  defp on_key(:fixing, _key, %{fix: %{running: true}} = state), do: {:noreply, state}

  # Correction terminée.
  defp on_key(:fixing, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :results}}

  # Touches communes aux écrans de navigation (q vaut partout ailleurs).
  defp on_key(_screen, %Event.Key{code: "q"}, state), do: {:stop, state}

  defp on_key(screen, %Event.Key{code: code}, state)
       when screen in @nav_screens and code in ["up", "k"],
       do: {:noreply, move(state, screen, -1)}

  defp on_key(screen, %Event.Key{code: code}, state)
       when screen in @nav_screens and code in ["down", "j"],
       do: {:noreply, move(state, screen, +1)}

  defp on_key(screen, %Event.Key{code: "m"}, %{findings: [_ | _]} = state)
       when screen in @nav_screens,
       do: {:noreply, write_mailmap(state)}

  defp on_key(screen, %Event.Key{code: "c"}, %{findings: [_ | _]} = state)
       when screen in @nav_screens,
       do: {:noreply, open_fix(state)}

  defp on_key(screen, %Event.Key{code: "r"}, %{findings: [_ | _]} = state)
       when screen in @nav_screens,
       do: {:noreply, open_recreate(state)}

  # Relance le scan du même compte (ex. : après une correction).
  defp on_key(screen, %Event.Key{code: "s"}, %{user: user} = state)
       when screen in @nav_screens and is_binary(user),
       do: launch_scan(state, user)

  # Résultats. v : couverture du scan ; Entrée : dépôts de la fuite.
  defp on_key(:results, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :home}}

  defp on_key(:results, %Event.Key{code: "v"}, state),
    do: {:noreply, %{state | screen: :coverage}}

  defp on_key(:coverage, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :results}}

  defp on_key(:results, %Event.Key{code: "enter"}, state) do
    case repo_groups(state) do
      [] -> {:noreply, state}
      _ -> {:noreply, %{state | screen: :repos, repo_selected: 0}}
    end
  end

  # Dépôts. Entrée : commits du dépôt.
  defp on_key(:repos, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :results}}

  defp on_key(:repos, %Event.Key{code: "enter"}, state),
    do: {:noreply, %{state | screen: :commits, commit_selected: 0}}

  # Commits. o : ouvre le commit dans le navigateur.
  defp on_key(:commits, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :repos}}

  defp on_key(:commits, %Event.Key{code: "o"}, state) do
    with %{url: url} when is_binary(url) <- current_commit(state), do: open_url(url)
    {:noreply, state}
  end

  defp on_key(_screen, _key, state), do: {:noreply, state}

  # Déplace la sélection du niveau courant, bornée à la liste affichée.
  defp move(state, screen, delta) do
    {field, count} =
      case screen do
        :results -> {:selected, length(state.findings)}
        :repos -> {:repo_selected, length(repo_groups(state))}
        :commits -> {:commit_selected, length(current_commits(state))}
      end

    value = state |> Map.fetch!(field) |> Kernel.+(delta) |> min(count - 1) |> max(0)
    Map.put(state, field, value)
  end

  # -- sélection courante -----------------------------------------------------

  defp current_finding(state), do: Enum.at(state.findings, state.selected)

  # Occurrences de la fuite courante regroupées par dépôt :
  # [{repo, [occurrence]}], dépôts les plus touchés d'abord.
  defp repo_groups(state) do
    case current_finding(state) do
      nil -> []
      finding -> group_by_repo(finding.occurrences)
    end
  end

  defp group_by_repo(occurrences) do
    occurrences
    |> Enum.group_by(& &1.repo)
    |> Enum.sort_by(fn {repo, occs} -> {-length(occs), repo} end)
  end

  defp current_repo(state), do: Enum.at(repo_groups(state), state.repo_selected)

  defp current_commits(state) do
    case current_repo(state) do
      {_repo, occs} -> occs
      nil -> []
    end
  end

  defp current_commit(state), do: Enum.at(current_commits(state), state.commit_selected)

  # -- remédiation ------------------------------------------------------------

  defp mailmap_path(%{profile: %{"login" => login}}), do: Path.expand("mailmap-#{login}.txt")
  defp mailmap_path(state), do: Path.expand("mailmap-#{state.user}.txt")

  defp write_mailmap(%{profile: %{"id" => id, "login" => login}} = state) do
    path = mailmap_path(state)
    content = Remediation.mailmap(state.findings, Remediation.noreply_email(id, login))

    case File.write(path, content) do
      :ok -> %{state | notice: {:ok, "Mailmap écrit : #{path}"}}
      {:error, reason} -> %{state | notice: {:error, "Écriture impossible (#{reason}) : #{path}"}}
    end
  end

  defp write_mailmap(state),
    do: %{state | notice: {:error, "Profil GitHub inconnu : impossible de générer le mailmap."}}

  # Prépare l'écran de confirmation de la correction automatique.
  defp open_fix(%{profile: %{"id" => id, "login" => login}} = state) do
    case Remediation.fix_plan(state.findings, login) do
      %{repos: []} ->
        %{
          state
          | notice:
              {:error,
               "Rien à réécrire dans tes branches. Restent des PR ou anciens commits ? Touche r."}
        }

      plan ->
        fix = new_fix(:rewrite, plan, login, id, commit_counts(state.findings, plan))
        %{state | screen: :fix_select, fix: fix}
    end
  end

  defp open_fix(state),
    do: %{state | notice: {:error, "Profil GitHub inconnu : relance un scan."}}

  # Recréation : efface aussi les PR et anciens commits encore servis.
  defp open_recreate(%{profile: %{"id" => id, "login" => login}} = state) do
    plan = Remediation.recreate_plan(state.findings, login)
    skipped = Remediation.recreate_skipped(state.findings, login)

    if plan.repos == [] and skipped == [] do
      %{state | notice: {:error, "Aucun de tes dépôts n'est concerné : rien à recréer."}}
    else
      # La liste reste vide le temps de vérifier les droits (admin) et la visibilité.
      fix = %{
        new_fix(:recreate, plan, login, id, plan.counts)
        | all_repos: [],
          chosen: MapSet.new(),
          visibility: :checking,
          skipped: skipped
      }

      check_visibility(plan.repos)
      check_scopes(%{state | screen: :fix_select, fix: fix})
    end
  end

  defp open_recreate(state), do: open_fix(state)

  # Droits admin requis (recréer = supprimer) ; la visibilité sert à marquer
  # les dépôts privés, moins exposés.
  defp check_visibility(repos) do
    parent = self()

    Task.start(fn ->
      visibility =
        Map.new(repos, fn repo ->
          case Client.get("/repos/#{repo}") do
            # Recréer = supprimer : il faut être admin (dépôt d'une orga).
            {:ok, %{"permissions" => %{"admin" => true}} = info} ->
              {repo, if(info["private"], do: :private, else: :public)}

            {:ok, %{"owner" => %{"login" => owner}}} ->
              {repo, {:not_admin, owner}}

            _ ->
              {repo, :unknown}
          end
        end)

      send(parent, {:visibility, visibility})
    end)
  end

  # `mode` : :rewrite (réécriture et push forcé) ou :recreate.
  defp new_fix(mode, plan, login, id, counts) do
    %{
      mode: mode,
      plan: plan,
      all_repos: plan.repos,
      chosen: MapSet.new(plan.repos),
      cursor: 0,
      counts: counts,
      login: login,
      noreply: Remediation.noreply_email(id, login),
      # Créé ici (événement), jamais dans render/2.
      confirm: ExRatatui.text_input_new(),
      # Droit delete_repo (recréation) : :checking, :ok, :missing,
      # :unknown (jeton fine-grained) ou {:error, message}.
      scope: nil,
      # Recréation : :checking, puis nombre de dépôts écartés (privés ou
      # introuvables).
      visibility: nil,
      # Recréation : dépôts concernés mais non proposés, [{dépôt, raison}].
      skipped: [],
      # Personnes qui recevront des notifications : :checking ou
      # %{dépôt => %{collaborators, watchers, open}}.
      audience: nil,
      # Défilement du texte de confirmation.
      scroll: 0,
      # Recréation : dépôts privés parmi ceux proposés.
      private: MapSet.new(),
      backup_root: nil,
      status: %{},
      running: false
    }
  end

  defp toggle(set, item),
    do: if(MapSet.member?(set, item), do: MapSet.delete(set, item), else: MapSet.put(set, item))

  # Nombre de commits à réécrire par dépôt (emails du plan, historique).
  defp commit_counts(findings, plan) do
    for f <- findings,
        f.check == :emails and f.subject in plan.emails,
        occ <- f.occurrences,
        Map.get(occ, :location, :history) == :history,
        occ.repo in plan.repos,
        uniq: true do
      {occ.repo, occ.sha}
    end
    |> Enum.frequencies_by(&elem(&1, 0))
  end

  # Ne garde que les dépôts cochés, dans l'ordre de la liste.
  defp select_repos(%{fix: fix} = state) do
    case Enum.filter(fix.all_repos, &MapSet.member?(fix.chosen, &1)) do
      [] ->
        %{state | notice: {:error, "Aucun dépôt sélectionné (Espace pour cocher)."}}

      repos ->
        fix = %{
          fix
          | plan: %{fix.plan | repos: repos},
            status: Map.new(repos, &{&1, :pending})
        }

        check_audience(repos)
        %{state | screen: :fix_confirm, fix: %{fix | audience: :checking}}
    end
  end

  # Qui sera notifié (souvent par email) par la réécriture ou la recréation.
  defp check_audience(repos) do
    parent = self()

    Task.start(fn ->
      audience =
        Map.new(repos, fn repo ->
          info =
            case Client.get("/repos/#{repo}") do
              {:ok, info} -> info
              _ -> %{}
            end

          owner = get_in(info, ["owner", "login"])

          collaborators =
            case Client.get_all("/repos/#{repo}/collaborators", [affiliation: "direct"],
                   max_pages: 5
                 ) do
              {:ok, list, _} -> Enum.count(list, &(&1["login"] != owner))
              _ -> nil
            end

          {repo,
           %{
             collaborators: collaborators,
             watchers: info["subscribers_count"],
             open: info["open_issues_count"]
           }}
        end)

      send(parent, {:audience, audience})
    end)
  end

  defp confirm_fix(%{fix: fix} = state) do
    typed = fix.confirm |> ExRatatui.text_input_get_value() |> String.trim()

    cond do
      String.downcase(typed) != String.downcase(fix.login) ->
        %{state | notice: {:error, "Tape exactement « #{fix.login} » pour confirmer."}}

      fix.mode == :recreate and fix.scope == :checking ->
        %{state | notice: {:error, "Vérification du droit delete_repo en cours, réessaie."}}

      # Sans ce droit, chaque ancien dépôt resterait à supprimer à la main.
      # Les droits sont relus à chaque essai : ils ont pu être ajoutés dans
      # un autre terminal.
      fix.mode == :recreate and fix.scope == :missing ->
        Client.reset()

        check_scopes(%{
          state
          | notice:
              {:error,
               "Droit delete_repo manquant : Tab pour l'ajouter (ou " <>
                 "#{GhLogin.command(:delete_repo)} dans un terminal), puis Entrée."}
        })

      true ->
        start_fix(state)
    end
  end

  defp start_fix(%{fix: fix} = state) do
    %{emails: emails, repos: repos} = fix.plan
    noreply = fix.noreply

    # Le manifeste permet aux scans suivants de rechercher ces anciens emails
    # et de vérifier si les anciens commits sont encore servis.
    case Backups.create(fix.login, emails, noreply, repos) do
      {:ok, backup_root} ->
        run_fix(state, backup_root)

      {:error, reason} ->
        %{
          state
          | notice: {:error, "Sauvegarde impossible (#{inspect(reason)}) : rien n'a été modifié."}
        }
    end
  end

  defp run_fix(%{fix: fix} = state, backup_root) do
    %{emails: emails, repos: repos} = plan = fix.plan
    noreply = fix.noreply
    parent = self()

    runner =
      case fix.mode do
        :rewrite ->
          fn repo, notify ->
            Rewriter.run(repo, emails, noreply, backup_root: backup_root, notify: notify)
          end

        :recreate ->
          fn repo, notify ->
            Recreator.run(repo, emails, noreply,
              backup_root: backup_root,
              notify: notify,
              old_shas: Map.get(plan.old_shas, repo, [])
            )
          end
      end

    # Un dépôt à la fois : les erreurs restent lisibles et GitHub n'est pas
    # sollicité en parallèle.
    {:ok, task} =
      Task.start(fn ->
        try do
          fix_repos(repos, parent, runner)
        after
          # Quoi qu'il arrive, l'écran sort de « en cours ».
          send(parent, :fix_done)
        end
      end)

    schedule_tick()
    now = System.monotonic_time(:millisecond)

    fix =
      Map.merge(fix, %{
        backup_root: backup_root,
        running: true,
        task: task,
        stopping: false,
        started_at: now,
        step_started_at: now,
        now: now
      })

    %{state | screen: :fixing, fix: fix}
  end

  # Traite les dépôts un par un. Une erreur sur un dépôt n'arrête pas les
  # suivants ; un message :stop arrête la boucle entre deux dépôts (jamais en
  # plein push).
  defp fix_repos([], _parent, _rewrite), do: :ok

  defp fix_repos([repo | rest] = repos, parent, rewrite) do
    receive do
      :stop ->
        Enum.each(repos, &send(parent, {:fix_progress, &1, :skipped}))
    after
      0 ->
        notify = &send(parent, {:fix_progress, repo, {:running, &1}})

        result =
          try do
            rewrite.(repo, notify)
          rescue
            e -> {:error, :crash, Exception.message(e)}
          end

        send(parent, {:fix_progress, repo, result})
        fix_repos(rest, parent, rewrite)
    end
  end

  # Rafraîchit l'écran chaque seconde pendant la correction (chronomètre).
  defp schedule_tick, do: Process.send_after(self(), :fix_tick, 1_000)

  defp open_url(url) do
    {cmd, args} =
      case :os.type() do
        {:win32, _} -> {"rundll32", ["url.dll,FileProtocolHandler", url]}
        {:unix, :darwin} -> {"open", [url]}
        _ -> {"xdg-open", [url]}
      end

    # Hors du processus TUI : un navigateur lent ne doit pas geler l'écran.
    Task.start(fn -> System.cmd(cmd, args, stderr_to_stdout: true) end)
  end

  # -- messages asynchrones ---------------------------------------------------

  @impl true
  def handle_info(:fix_console, state) do
    _ = WinConsole.disable_vt_input()
    check_auth()
    {:noreply, state}
  end

  def handle_info({:auth_status, auth}, state) do
    # Pré-remplit la cible avec le compte connecté, si rien n'est saisi.
    with %{login: login} when is_binary(login) <- auth,
         "" <- ExRatatui.text_input_get_value(state.input) do
      ExRatatui.text_input_insert_str(state.input, login)
    end

    {:noreply, %{state | auth: auth}}
  end

  # Sortie de gh auth login : code à usage unique et adresse de validation.
  def handle_info({port, {:data, data}}, %{login: %{port: port} = login} = state) do
    output = login.output <> data
    %{code: code, url: url} = GhLogin.parse(output)

    # Ouvre le navigateur dès que l'adresse et le code sont connus.
    if url && code && is_nil(login.url), do: open_url(url)

    {:noreply, %{state | login: %{login | output: output, code: code, url: url}}}
  end

  def handle_info({port, {:exit_status, status}}, %{login: %{port: port} = login} = state) do
    cond do
      status == 0 and login.mode == :delete_repo ->
        # Le vrai juge est le jeton : check_scopes relit ses droits.
        Client.reset()
        state = %{state | screen: login.return, login: nil}
        {:noreply, check_scopes(%{state | notice: {:ok, "Vérification du droit delete_repo…"}})}

      status == 0 ->
        Client.reset()
        check_auth()

        {:noreply,
         %{state | screen: login.return, login: nil, notice: {:ok, "Connecté à GitHub."}}}

      true ->
        # Reste sur l'écran pour que la sortie de gh soit lisible (un
        # message en pied de page disparaît à la touche suivante).
        {:noreply, %{state | login: %{login | port: nil, failed: status}}}
    end
  end

  def handle_info({:scopes, result}, %{fix: %{mode: :recreate} = fix} = state) do
    scope = scope_status(result)

    notice =
      case {state.notice, scope} do
        {{:ok, "Vérification du droit delete_repo…"}, :ok} ->
          {:ok, "Droit delete_repo ajouté : Entrée pour lancer la recréation."}

        {{:ok, "Vérification du droit delete_repo…"}, :missing} ->
          {:error,
           "gh a fini mais le jeton n'a toujours pas delete_repo : lance " <>
             "#{GhLogin.command(:delete_repo)} dans un terminal, puis Entrée ici."}

        {notice, _} ->
          notice
      end

    {:noreply, %{state | notice: notice, fix: %{fix | scope: scope}}}
  end

  def handle_info(
        {:visibility, visibility},
        %{screen: :fix_select, fix: %{mode: :recreate, visibility: :checking} = fix} = state
      ) do
    repos = Remediation.exposed_repos(fix.plan.repos, visibility)

    # Les écartés restent affichés avec leur raison : un dépôt qui manque
    # sans explication fait croire à un oubli.
    hidden =
      for repo <- fix.plan.repos, repo not in repos do
        case Map.get(visibility, repo) do
          {:not_admin, owner} ->
            {repo, "pas admin : seul un admin de #{owner} peut le recréer (ou lui demander)"}

          _ ->
            {repo, "introuvable via l'API (supprimé, renommé ou accès refusé)"}
        end
      end

    fix = %{
      fix
      | all_repos: repos,
        chosen: MapSet.new(repos),
        cursor: 0,
        visibility: length(hidden),
        private: for(r <- repos, visibility[r] == :private, into: MapSet.new(), do: r),
        skipped: Enum.sort(hidden ++ fix.skipped)
    }

    {:noreply, %{state | fix: fix}}
  end

  def handle_info(
        {:scan_done, user, {:ok, findings, coverage, profile}},
        %{screen: :scanning, user: user} = state
      ) do
    {:noreply,
     %{
       state
       | screen: :results,
         findings: findings,
         coverage: coverage,
         profile: profile,
         managed: managed_repos(findings),
         selected: 0
     }}
  end

  def handle_info({:scan_done, user, {:error, reason}}, %{screen: :scanning, user: user} = state) do
    {:noreply, %{state | screen: :home, error: format_error(reason)}}
  end

  def handle_info({:fix_progress, repo, status}, %{fix: %{} = fix} = state) do
    now = System.monotonic_time(:millisecond)

    fix = %{
      fix
      | status: Map.put(fix.status, repo, status),
        step_started_at: now,
        now: now
    }

    {:noreply, %{state | fix: fix}}
  end

  def handle_info(:fix_done, %{fix: %{} = fix} = state),
    do:
      {:noreply,
       %{state | fix: %{fix | running: false, now: System.monotonic_time(:millisecond)}}}

  def handle_info(:fix_tick, %{fix: %{running: true} = fix} = state) do
    schedule_tick()
    {:noreply, %{state | fix: %{fix | now: System.monotonic_time(:millisecond)}}}
  end

  def handle_info({:audience, audience}, %{fix: %{audience: :checking} = fix} = state),
    do: {:noreply, %{state | fix: %{fix | audience: audience}}}

  # Messages périmés (scan annulé) ou inconnus
  def handle_info(_msg, state), do: {:noreply, state}

  # -- scan -------------------------------------------------------------------

  defp start_scan(state) do
    user =
      state.input
      |> ExRatatui.text_input_get_value()
      |> String.trim()
      |> String.trim_leading("@")

    cond do
      user == "" ->
        {:noreply, state}

      not valid_username?(user) ->
        {:noreply, %{state | error: "Pseudo GitHub invalide."}}

      true ->
        launch_scan(state, user)
    end
  end

  defp launch_scan(state, user) do
    parent = self()
    {:ok, _} = Task.start(fn -> send(parent, {:scan_done, user, scan(user)}) end)
    {:noreply, %{state | screen: :scanning, user: user, error: nil}}
  end

  # Le profil (id, login exact) sert à construire l'adresse noreply.
  defp scan(user) do
    with {:ok, profile} <- Client.get("/users/#{user}"),
         {:ok, findings, coverage} <- Scanner.run(profile["login"]) do
      {:ok, findings, coverage, profile}
    end
  end

  defp valid_username?(user), do: Regex.match?(~r/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,38})$/, user)
  defp format_error(:not_found), do: "Utilisateur introuvable."

  defp format_error({:rate_limited, _} = reason),
    do:
      "#{String.capitalize(Client.describe_error(reason))}. Connecte-toi (Tab) pour une limite plus haute."

  defp format_error(other), do: "Erreur : #{Client.describe_error(other)}"

  # -- vues -------------------------------------------------------------------

  defp body_widgets(%{screen: :home} = state, body) do
    [input_rect, auth_rect, status_rect] =
      Layout.split(body, :vertical, [{:length, 3}, {:length, 4}, {:min, 0}])

    status =
      case state.error do
        nil ->
          %Paragraph{text: "\n  Entre un pseudo GitHub puis appuie sur Entrée.", style: @dim}

        message ->
          %Paragraph{text: "\n  #{message}", style: %Style{fg: :red, modifiers: [:bold]}}
      end

    [
      {%TextInput{
         state: state.input,
         placeholder: "Pseudo GitHub…",
         block: block(" Cible ", :yellow)
       }, input_rect},
      {auth_widget(state.auth), auth_rect},
      {status, status_rect}
    ]
  end

  defp body_widgets(%{screen: :login, login: %{failed: status} = login}, body)
       when is_integer(status) do
    output =
      login.output
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.take(-12)
      |> Enum.map_join("\n", &("    " <> &1))

    text = """

      gh s'est arrêté (code #{status}). Sa sortie :

    #{if output == "", do: "    (rien)", else: output}

      Lance plutôt cette commande dans un terminal :

        #{GhLogin.command(login.mode)}

      puis reviens ici (Esc) : le droit est revérifié à la confirmation.
    """

    [{%Paragraph{text: text, block: block(" Échec de gh ", :red)}, body}]
  end

  defp body_widgets(%{screen: :login, login: login}, body) do
    code = login.code || "…"

    text = """

      1. Ton navigateur s'ouvre sur #{login.url || "https://github.com/login/device"}
         (sinon : touche o, ou ouvre ce lien toi-même).

      2. Saisis ce code (déjà copié dans le presse-papiers) :

             #{code}

      3. Autorise « GitHub CLI », puis reviens ici : sfumato continue tout seul.

      En attente de la validation dans le navigateur…

      Le jeton est conservé par gh (gestionnaire d'identifiants de Windows)
      et servira aussi à la CLI gh. Pour le retirer : gh auth logout.
    """

    title =
      if login.mode == :delete_repo,
        do: " Ajout du droit delete_repo (recréation des dépôts) ",
        else: " Connexion à GitHub "

    [{%Paragraph{text: text, block: block(title, :cyan)}, body}]
  end

  defp body_widgets(%{screen: :scanning} = state, body) do
    token =
      if Client.authenticated?(),
        do: "",
        else:
          "\n\n  Aucun jeton GitHub (gh auth login ou GITHUB_TOKEN) : l'API limite à\n" <>
            "  60 requêtes/heure, le scan sera probablement incomplet."

    [
      {%Paragraph{
         text:
           "\n  Scan de @#{state.user} en cours…\n\n" <>
             "  Historique complet de tes dépôts, wikis et gists, recherche sur tout\n" <>
             "  GitHub, compte et anciens commits : compter quelques minutes." <> token,
         style: %Style{fg: :yellow},
         block: block(" Scan ", :dark_gray)
       }, body}
    ]
  end

  defp body_widgets(%{screen: :results, findings: []} = state, body) do
    [
      {%Paragraph{
         text:
           "\n  Aucune fuite détectée pour @#{state.user}.\n\n" <>
             "  Toutes les vérifications sont allées au bout. Ce qui a été vérifié :\n\n" <>
             coverage_text(state.coverage),
         wrap: true,
         style: %Style{fg: :green},
         block: block(" Résultats ", :green)
       }, body}
    ]
  end

  defp body_widgets(%{screen: :coverage} = state, body) do
    [
      {%Paragraph{
         text: "\n" <> coverage_text(state.coverage) <> "\n\n" <> coverage_limits(),
         wrap: true,
         block: block(" Couverture du scan ", :cyan)
       }, body}
    ]
  end

  # Niveau 1 : les fuites
  defp body_widgets(%{screen: :results} = state, body) do
    finding = current_finding(state)

    split_view(
      body,
      list(
        Enum.map(state.findings, &"[#{severity_label(&1.severity)}] #{&1.title}"),
        state.selected,
        " Fuites (#{length(state.findings)}) "
      ),
      detail(finding_text(finding))
    )
  end

  # Correction automatique : choix des dépôts
  defp body_widgets(%{screen: :fix_select, fix: %{visibility: :checking}}, body) do
    [
      {%Paragraph{
         text: "\n  Vérification des droits et de la visibilité des dépôts…",
         style: %Style{fg: :yellow},
         block: block(" Dépôts à recréer ", :red)
       }, body}
    ]
  end

  defp body_widgets(%{screen: :fix_select, fix: fix}, body) do
    total = length(fix.all_repos)
    count = MapSet.size(fix.chosen)

    hidden =
      case fix.visibility do
        n when is_integer(n) and n > 0 -> "· #{n} écarté(s), voir en bas "
        _ -> ""
      end

    items =
      Enum.map(fix.all_repos, fn repo ->
        box = if MapSet.member?(fix.chosen, repo), do: "[x]", else: "[ ]"
        n = Map.get(fix.counts, repo, 0)
        tag = if MapSet.member?(fix.private, repo), do: " · privé (moins grave)", else: ""
        "#{box} #{repo} (#{n} commit#{if n > 1, do: "s"})#{tag}"
      end)

    list =
      {%ListWidget{
         items: if(items == [], do: ["(aucun dépôt à recréer)"], else: items),
         selected: if(items == [], do: nil, else: fix.cursor),
         highlight_style: %Style{modifiers: [:bold, :reversed]},
         scroll_padding: 2,
         block:
           block(
             " Dépôts à #{if fix.mode == :recreate, do: "recréer", else: "corriger"} : " <>
               "#{count}/#{total} sélectionné(s) #{hidden}",
             :red
           )
       }, body}

    case Map.get(fix, :skipped, []) do
      [] ->
        [list]

      skipped ->
        lines = Enum.map_join(skipped, "\n", fn {repo, why} -> "  #{repo} : #{why}" end)
        height = min(length(skipped) + 2, div(body.height, 2))
        [list_rect, skip_rect] = Layout.split(body, :vertical, [{:min, 3}, {:length, height}])

        [
          put_elem(list, 1, list_rect),
          {%Paragraph{
             text: lines,
             wrap: true,
             style: %Style{fg: :dark_gray},
             block: block(" Non proposés (#{length(skipped)}) ", :dark_gray)
           }, skip_rect}
        ]
    end
  end

  # Correction automatique : confirmation
  defp body_widgets(%{screen: :fix_confirm, fix: fix}, body) do
    [text_rect, input_rect] = Layout.split(body, :vertical, [{:min, 0}, {:length, 3}])
    repos = Enum.map_join(fix.plan.repos, "\n", &"    #{&1}")
    emails = Enum.map_join(fix.plan.emails, "\n", &"    #{&1}")

    {text, title} =
      if fix.mode == :recreate,
        do: {recreate_text(fix, repos, emails), " Recréation des dépôts "},
        else: {rewrite_text(fix, repos, emails), " Correction automatique "}

    [
      {%Paragraph{text: text, wrap: true, scroll: {fix.scroll, 0}, block: block(title, :red)},
       text_rect},
      {%TextInput{
         state: fix.confirm,
         placeholder: "Tape « #{fix.login} » pour confirmer…",
         block: block(" Confirmation ", :red)
       }, input_rect}
    ]
  end

  # Correction automatique : progression
  defp body_widgets(%{screen: :fixing, fix: fix}, body) do
    [summary_rect, list_rect] = Layout.split(body, :vertical, [{:length, 5}, {:min, 0}])
    repos = fix.plan.repos
    color = if fix.running, do: :yellow, else: :green

    # La liste suit le dépôt en cours : sur un petit terminal, il resterait
    # sinon hors de l'écran et la correction aurait l'air figée.
    # Une fois terminé, elle montre le premier échec s'il y en a un.
    current =
      Enum.find_index(repos, &match?({:running, _}, fix.status[&1])) ||
        Enum.find_index(repos, &(fix.status[&1] == :pending)) ||
        Enum.find_index(repos, &match?({:error, _, _}, fix.status[&1])) ||
        0

    [
      {%Paragraph{text: fix_summary(fix), wrap: true, block: block(" Correction ", color)},
       summary_rect},
      {%ListWidget{
         items: Enum.map(repos, &fix_line(&1, fix.status[&1])),
         selected: current,
         highlight_style: %Style{modifiers: [:bold]},
         scroll_padding: 2,
         block: block(" Dépôts ", :dark_gray)
       }, list_rect}
    ]
  end

  # Niveau 2 : les dépôts de la fuite
  defp body_widgets(%{screen: :repos} = state, body) do
    groups = repo_groups(state)
    {repo, occs} = current_repo(state)

    split_view(
      body,
      list(
        Enum.map(groups, fn {r, o} ->
          "#{ownership_tag(state, r)} #{r} (#{length(o)})#{private_tag(o)}"
        end),
        state.repo_selected,
        " Dépôts (#{length(groups)}) · #{current_finding(state).subject || current_finding(state).title} "
      ),
      detail(
        Enum.map_join(occs, "\n", &("  " <> commit_line(&1))) <>
          "\n\n" <> remediation_text(state, repo, occs),
        " Commits "
      )
    )
  end

  # Niveau 3 : les commits du dépôt
  defp body_widgets(%{screen: :commits} = state, body) do
    {repo, occs} = current_repo(state)

    split_view(
      body,
      list(Enum.map(occs, &commit_line/1), state.commit_selected, " #{repo} (#{length(occs)}) "),
      detail(commit_text(current_commit(state)), " Commit ")
    )
  end

  defp recreate_text(fix, repos, emails) do
    """

      Pour chacun de ces #{length(fix.plan.repos)} dépôt(s) :
    #{repos}

      1. sauvegarde complète (dépôt, PR et wiki) dans sfumato-backups/ ;
      2. réécriture des commits qui utilisent :
    #{emails}
         -> #{fix.noreply}
      3. l'ancien dépôt est renommé <nom>#{Recreator.suffix()} ; un nouveau dépôt,
         au nom d'origine et avec les mêmes réglages, reçoit l'historique corrigé ;
      4. migration : issues (transférées avec leurs commentaires), PR (recréées
         si ouvertes, sinon archivées en issues fermées), releases et leurs
         fichiers, labels, milestones, collaborateurs, équipes, wiki ;
      5. suppression de l'ancien dépôt : ses anciens commits et ses PR ne sont
         plus servis par GitHub. Si la migration est incomplète, il est gardé
         en privé et rien n'est supprimé.

      Perdus : étoiles, watchers. À refaire : webhooks, secrets, protections de
      branches, Pages (liste dans le rapport). Un dépôt public avec des forks
      est refusé : les forks garderaient les anciens commits.

    #{notify_warning(fix)}#{org_warning(fix)}  Droit delete_repo : #{scope_label(fix.scope)}
    """
  end

  # Ce qui enverra des notifications (souvent des emails) à d'autres
  # personnes, avec les chiffres de chaque dépôt.
  defp notify_warning(%{audience: :checking}),
    do: "  Notifications : vérification des collaborateurs et watchers…\n\n"

  defp notify_warning(%{audience: audience} = fix) when is_map(audience) do
    lines =
      for repo <- fix.plan.repos,
          a = Map.get(audience, repo, %{}),
          parts = audience_parts(a, fix.mode),
          parts != [] do
        "    #{repo} : #{Enum.join(parts, ", ")}"
      end

    case lines do
      [] ->
        "  Notifications : personne d'autre que toi n'est abonné à ces dépôts.\n\n"

      lines ->
        "  ATTENTION, d'autres personnes vont recevoir des notifications (souvent\n" <>
          "  par email) :\n" <>
          Enum.join(lines, "\n") <>
          "\n" <> notify_details(fix.mode) <> "  Préviens-les avant de confirmer.\n\n"
    end
  end

  defp notify_warning(_fix), do: ""

  defp audience_parts(a, mode) do
    [
      mode == :recreate && a[:collaborators] && a.collaborators > 0 &&
        "#{a.collaborators} collaborateur(s) réinvité(s)",
      a[:watchers] && a.watchers > 1 && "#{a.watchers - 1} watcher(s)",
      a[:open] && a.open > 0 && "#{a.open} issue(s)/PR ouverte(s)"
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp notify_details(:recreate) do
    "  Les collaborateurs reçoivent une invitation à accepter de nouveau ; les\n" <>
      "  personnes abonnées aux issues transférées et aux PR recréées sont\n" <>
      "  notifiées. Les @mentions des PR archivées et des releases sont\n" <>
      "  neutralisées (personne n'est cité de nouveau).\n"
  end

  defp notify_details(_rewrite) do
    "  Le push forcé apparaît dans les PR ouvertes (« force-pushed ») et notifie\n" <>
      "  leurs participants ; les watchers le voient passer.\n"
  end

  # Dépôts d'organisation : d'autres personnes travaillent dessus.
  defp org_warning(fix) do
    case Enum.reject(fix.plan.repos, &Remediation.owned?(&1, fix.login)) do
      [] ->
        ""

      repos ->
        "  ATTENTION, dépôts d'organisation (#{Enum.join(repos, ", ")}) : préviens\n" <>
          "  l'équipe. Leurs clones locaux et branches non poussées divergeront\n" <>
          "  (à re-cloner), la CI et les intégrations de l'orga sont à revérifier.\n" <>
          "  L'orga doit aussi autoriser ses membres à créer et supprimer des\n" <>
          "  dépôts ; sinon l'ancien est gardé en privé, rien n'est perdu.\n\n"
    end
  end

  defp scope_label(:checking), do: "vérification…"
  defp scope_label(:ok), do: "OK"
  defp scope_label(:missing), do: "MANQUANT (Tab pour l'ajouter via gh)"

  defp scope_label(:unknown),
    do: "inconnu (jeton fine-grained : il faut « Administration : write »)"

  defp scope_label({:error, message}), do: "non vérifiable (#{message})"
  defp scope_label(_), do: "?"

  defp rewrite_text(fix, repos, emails) do
    """

      Pour chacun de ces #{length(fix.plan.repos)} dépôt(s) :
    #{repos}

      1. sauvegarde complète (clone mirror) dans sfumato-backups/ ;
      2. réécriture des commits (auteur et committer) qui utilisent :
    #{emails}
         -> #{fix.noreply}
      3. push forcé de toutes les branches et tags sur GitHub.

      Les SHA changent : les autres clones devront re-cloner, les commits
      signés perdent leur signature. Les PR et les anciens SHA gardent
      l'ancien email : la touche r (recréation) les efface pour de bon.
      Les dépôts au-delà de la limite du scan ne sont pas traités.

    #{notify_warning(fix)}
    """
  end

  defp split_view(body, left, right) do
    [left_rect, right_rect] =
      Layout.split(body, :horizontal, [{:percentage, 45}, {:percentage, 55}])

    [{left, left_rect}, {right, right_rect}]
  end

  defp list(items, selected, title) do
    %ListWidget{
      items: items,
      selected: selected,
      highlight_symbol: "› ",
      highlight_style: @highlight,
      block: block(title, :yellow)
    }
  end

  defp detail(text, title \\ " Détail "),
    do: %Paragraph{text: text, wrap: true, block: block(title, :dark_gray)}

  defp finding_text(f) do
    repos =
      case group_by_repo(f.occurrences) do
        [] ->
          ""

        groups ->
          lines =
            Enum.map_join(groups, "\n", fn {repo, o} ->
              "    #{repo} (#{length(o)})#{private_tag(o)}"
            end)

          "\n\n  Dépôts concernés :\n#{lines}\n\n  Entrée : voir les dépôts et commits"
      end

    "\n  #{f.title}\n\n  #{f.detail}#{repos}\n\n  Correction :\n  #{f.fix}"
  end

  defp commit_text(c) do
    """

      #{c.message}

      Dépôt   : #{c.repo}
      Commit  : #{c.sha}
      Date    : #{c.date || "inconnue"}
      Rôle    : #{roles_label(c.roles)}
      Lien    : #{c.url || "—"}
    #{if Map.get(c, :private), do: "\n  Dépôt privé : moins grave, visible seulement de tes collaborateurs.\n  À corriger avant de le rendre public.", else: ""}
    """
  end

  defp private_tag([occ | _]),
    do: if(Map.get(occ, :private), do: " · privé, moins grave", else: "")

  defp private_tag(_), do: ""

  defp commit_line(c),
    do: "#{short_sha(c.sha)}  #{short_date(c.date)}  #{location_tag(c)}#{c.message}"

  defp location_tag(%{location: :pull_request}), do: "[PR] "
  defp location_tag(%{location: :stale}), do: "[ancien] "
  defp location_tag(_), do: ""

  defp coverage_text([]), do: "  (aucune information de couverture)"
  defp coverage_text(notes), do: Enum.map_join(notes, "\n", &"  ✓ #{&1}")

  defp coverage_limits do
    """
      Hors de portée de sfumato :
      - les dépôts privés d'autres personnes, et les forks ou clones déjà faits ;
      - les archives publiques (GH Archive, Software Heritage) déjà constituées ;
      - la recherche GitHub ne couvre que les branches par défaut, avec un
        index parfois en retard sur les dernières réécritures.\
    """
  end

  defp short_sha(sha), do: String.slice(sha, 0, 7)
  defp short_date(nil), do: "          "
  defp short_date(date), do: String.slice(date, 0, 10)

  defp roles_label([:author, :committer]), do: "auteur et committer"
  defp roles_label([:author]), do: "auteur"
  defp roles_label([:committer]), do: "committer"

  defp fix_summary(fix) do
    statuses = Enum.map(fix.plan.repos, &fix.status[&1])
    total = length(statuses)

    done =
      Enum.count(statuses, &match?({tag, _} when tag in [:ok], &1)) +
        Enum.count(statuses, &match?({:error, _, _}, &1))

    count = fn pred -> Enum.count(statuses, pred) end

    outcome =
      if fix.mode == :recreate,
        do:
          "#{count.(&match?({:ok, %{deleted: true}}, &1))} recréé(s) · " <>
            "#{count.(&match?({:ok, %{deleted: false}}, &1))} à finir (voir le rapport) · ",
        else:
          "#{count.(&(&1 == {:ok, :rewritten}))} réécrit(s) · " <>
            "#{count.(&(&1 == {:ok, :unchanged}))} inchangé(s) · "

    tally =
      outcome <>
        "#{count.(&match?({:error, _, _}, &1))} échec(s)" <>
        case count.(&(&1 == :skipped)) do
          0 -> ""
          n -> " · #{n} non traité(s)"
        end

    elapsed = duration(fix.now - fix.started_at)

    status =
      cond do
        not fix.running ->
          "  Terminé en #{elapsed}. Sauvegardes#{if fix.mode == :recreate, do: " et rapports"} : " <>
            "#{fix.backup_root}\n" <>
            "  Relance un scan pour vérifier."

        fix.stopping ->
          "  Arrêt demandé : fin du dépôt en cours, puis arrêt (#{elapsed})."

        true ->
          {repo, step} =
            Enum.find_value(fix.plan.repos, {"…", nil}, fn r ->
              with {:running, step} <- fix.status[r], do: {r, step}, else: (_ -> nil)
            end)

          "  En cours : #{repo} (#{step_label(step)}, depuis #{duration(fix.now - fix.step_started_at)})" <>
            " · total #{elapsed}\n  Ne ferme pas le terminal. Esc : arrêter après ce dépôt."
      end

    "  #{done}/#{total} dépôt(s) traité(s) : #{tally}\n" <> status
  end

  defp step_label(:backup), do: "sauvegarde"
  defp step_label(:rewrite), do: "réécriture"
  defp step_label(:push), do: "push forcé"
  defp step_label(:inspect), do: "vérifications"
  defp step_label(:rename), do: "renommage de l'ancien dépôt"
  defp step_label(:create), do: "création du nouveau dépôt"
  defp step_label(:migrate), do: "migration issues, PR, releases"
  defp step_label(:delete), do: "suppression de l'ancien dépôt"
  defp step_label(:verify), do: "vérification des anciens commits"
  defp step_label(_), do: "démarrage"

  defp duration(ms) do
    s = div(max(ms, 0), 1000)
    if s < 60, do: "#{s} s", else: "#{div(s, 60)} min #{rem(s, 60)} s"
  end

  defp fix_line(repo, :skipped), do: "  -  #{repo}  non traité (arrêt demandé)"
  defp fix_line(repo, :pending), do: "  ·  #{repo}  en attente"
  defp fix_line(repo, {:running, step}), do: "  …  #{repo}  #{step_label(step)}"
  defp fix_line(repo, {:ok, :rewritten}), do: "  ✓  #{repo}  réécrit et poussé"
  defp fix_line(repo, {:ok, :unchanged}), do: "  =  #{repo}  rien à changer"

  defp fix_line(repo, {:ok, %{deleted: true} = report}),
    do: "  ✓  #{repo}  recréé, anciens commits effacés#{report_hint(report)}"

  defp fix_line(repo, {:ok, %{deleted: false} = report}),
    do: "  !  #{repo}  recréé, ancien gardé en privé#{report_hint(report)}"

  defp fix_line(repo, {:error, step, out}) do
    # Les dernières lignes de git portent la cause (ex. : branche protégée).
    reason = out |> String.split("\n", trim: true) |> Enum.take(-2) |> Enum.join(" / ")
    "  ✗  #{repo}  échec (#{step}) : #{reason}"
  end

  defp report_hint(%{problems: [], report_path: path}), do: " · rapport : #{path}"

  defp report_hint(%{problems: problems, report_path: path}),
    do: " · #{length(problems)} problème(s), voir #{path}"

  defp owned?(state, repo),
    do: MapSet.member?(state.managed, repo) or Remediation.owned?(repo, target_login(state))

  defp managed_repos(findings) do
    for f <- findings,
        occ <- f.occurrences,
        Map.get(occ, :managed),
        into: MapSet.new(),
        do: occ.repo
  end

  defp target_login(%{profile: %{"login" => login}}), do: login
  defp target_login(state), do: state.user

  defp ownership_tag(state, repo), do: if(owned?(state, repo), do: "[à toi]  ", else: "[externe]")

  defp remediation_text(state, repo, occs) do
    locations = occs |> Enum.map(&Map.get(&1, :location, :history)) |> MapSet.new()

    cond do
      not owned?(state, repo) ->
        "  Dépôt externe : seul son mainteneur peut réécrire l'historique.\n" <>
          "  Tu peux lui demander, mais un refus est courant (SHA cassés)."

      MapSet.member?(locations, :history) ->
        "  Correction : touche c (automatique, avec sauvegarde), ou m pour\n" <>
          "  un mailmap à utiliser avec git filter-repo.\n" <>
          "  Les commits marqués [PR] ou [ancien] ne sont pas réécrivables :\n" <>
          "  touche r pour recréer le dépôt et les effacer pour de bon."

      true ->
        "  Commits marqués [PR] (refs/pull en lecture seule) ou [ancien]\n" <>
          "  (remplacés mais encore servis par SHA) : touche r pour recréer le\n" <>
          "  dépôt (issues, PR et releases migrées, ancien dépôt supprimé)."
    end
  end

  defp severity_label(:high), do: "ÉLEVÉ"
  defp severity_label(:medium), do: "MOYEN"
  defp severity_label(:low), do: "FAIBLE"

  defp header_widget(state) do
    target = if state.user, do: " · @#{state.user}", else: ""

    %Paragraph{
      text: "  sfumato · audit d'empreinte GitHub#{target}",
      style: %Style{fg: :cyan, modifiers: [:bold]},
      block: %Block{borders: [:all], border_type: :rounded, border_style: @dim}
    }
  end

  defp auth_widget(:unknown),
    do: %Paragraph{text: "\n  GitHub : vérification de la connexion…", style: @dim}

  defp auth_widget(nil) do
    %Paragraph{
      text:
        "\n  GitHub : non connecté. Tab pour te connecter (recommandé : sans connexion,\n" <>
          "  l'API limite à 60 requêtes/heure et le scan risque d'être incomplet).",
      style: %Style{fg: :yellow}
    }
  end

  defp auth_widget(%{source: source, login: login}) do
    via = if source == :env, do: "GITHUB_TOKEN", else: "gh"
    who = if login, do: "@#{login}", else: "jeton présent"

    %Paragraph{
      text: "\n  GitHub : connecté (#{who}, via #{via}).",
      style: %Style{fg: :green}
    }
  end

  defp footer_widget(%{notice: {:ok, text}}),
    do: %Paragraph{text: "  " <> text, style: %Style{fg: :green, modifiers: [:bold]}}

  defp footer_widget(%{notice: {:error, text}}),
    do: %Paragraph{text: "  " <> text, style: %Style{fg: :red, modifiers: [:bold]}}

  defp footer_widget(state), do: %Paragraph{text: "  " <> footer_text(state), style: @dim}

  defp footer_text(%{screen: :home}), do: "Entrée scanner · Tab connexion GitHub · Esc quitter"
  defp footer_text(%{screen: :login, login: %{failed: s}}) when is_integer(s), do: "Esc retour"
  defp footer_text(%{screen: :login}), do: "o rouvrir le navigateur · Esc annuler"
  defp footer_text(%{screen: :scanning}), do: "Esc annuler"
  defp footer_text(%{screen: :results, findings: []}), do: "s rescanner · Esc retour · q quitter"

  defp footer_text(%{screen: :results}),
    do:
      "↑/↓ · Entrée dépôts · s rescanner · c corriger · r recréer · m mailmap · v couverture · Esc retour · q quitter"

  defp footer_text(%{screen: :coverage}), do: "Esc retour · q quitter"

  defp footer_text(%{screen: :repos}),
    do:
      "↑/↓ · Entrée commits · s rescanner · c corriger · r recréer · m mailmap · Esc retour · q quitter"

  defp footer_text(%{screen: :commits}),
    do:
      "↑/↓ · o navigateur · s rescanner · c corriger · r recréer · m mailmap · Esc retour · q quitter"

  defp footer_text(%{screen: :fix_select}),
    do: "↑/↓ naviguer · Espace cocher · a tout (dé)cocher · Entrée continuer · Esc annuler"

  defp footer_text(%{screen: :fix_confirm, fix: %{mode: :recreate}}),
    do:
      "↑/↓ défiler · Entrée confirmer · Tab ajouter le droit delete_repo · Esc retour au choix des dépôts"

  defp footer_text(%{screen: :fix_confirm}),
    do: "↑/↓ défiler · Entrée confirmer · Esc retour au choix des dépôts"

  defp footer_text(%{screen: :fixing, fix: %{running: true, stopping: true}}),
    do: "Arrêt après le dépôt en cours…"

  defp footer_text(%{screen: :fixing, fix: %{running: true}}),
    do: "Correction en cours · Esc arrêter après ce dépôt"

  defp footer_text(%{screen: :fixing}), do: "Esc retour aux résultats · q quitter"

  defp block(title, color) do
    %Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: color}
    }
  end
end
