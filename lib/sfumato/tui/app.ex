defmodule Sfumato.TUI.App do
  @moduledoc """
  TUI principal (runtime callback d'ExRatatui).

  Écrans : `:home` (saisie du pseudo) -> `:scanning` -> `:results`
  (fuites) -> `:repos` (dépôts de la fuite) -> `:commits` (commits du dépôt).
  Entrée descend d'un niveau, Esc remonte.
  Le scan tourne dans une Task ; le résultat revient par `handle_info/2`.
  """

  use ExRatatui.App

  alias ExRatatui.{Event, Layout, Style}
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Widgets.{Block, Paragraph, TextInput}
  # Alias renommé pour ne pas masquer le module List d'Elixir.
  alias ExRatatui.Widgets.List, as: ListWidget
  alias Sfumato.Scanner
  alias Sfumato.TUI.WinConsole

  @highlight %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
  @dim %Style{fg: :dark_gray}

  # -- cycle de vie -------------------------------------------------------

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

  # -- événements clavier -------------------------------------------------

  @impl true
  def handle_event(%Event.Key{kind: "press"} = key, state) do
    key = normalize_key(key)
    if quit_combo?(key), do: {:stop, state}, else: on_key(state.screen, key, state)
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

  # Accueil
  defp on_key(:home, %Event.Key{code: "esc"}, state), do: {:stop, state}
  defp on_key(:home, %Event.Key{code: "enter"}, state), do: start_scan(state)

  defp on_key(:home, %Event.Key{code: code}, state) do
    :ok = ExRatatui.text_input_handle_key(state.input, code)
    {:noreply, state}
  end

  # Scan en cours : Esc annule (le résultat tardif sera ignoré)
  defp on_key(:scanning, %Event.Key{code: "esc"}, state),
    do: {:noreply, %{state | screen: :home, user: nil}}

  defp on_key(:scanning, _key, state), do: {:noreply, state}

  # Navigation (résultats, dépôts, commits) : touches communes
  defp on_key(_screen, %Event.Key{code: "q"}, state), do: {:stop, state}

  defp on_key(screen, %Event.Key{code: code}, state) when code in ["up", "k"],
    do: {:noreply, move(state, screen, -1)}

  defp on_key(screen, %Event.Key{code: code}, state) when code in ["down", "j"],
    do: {:noreply, move(state, screen, +1)}

  # Résultats -> dépôts de la fuite sélectionnée
  defp on_key(:results, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :home}}

  defp on_key(:results, %Event.Key{code: "enter"}, state) do
    case repo_groups(state) do
      [] -> {:noreply, state}
      _ -> {:noreply, %{state | screen: :repos, repo_selected: 0}}
    end
  end

  # Dépôts -> commits du dépôt sélectionné
  defp on_key(:repos, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :results}}

  defp on_key(:repos, %Event.Key{code: "enter"}, state),
    do: {:noreply, %{state | screen: :commits, commit_selected: 0}}

  # Commits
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

  # -- sélection courante -------------------------------------------------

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

  # -- messages asynchrones ----------------------------------------------

  @impl true
  def handle_info(:fix_console, state) do
    _ = WinConsole.disable_vt_input()
    {:noreply, state}
  end

  def handle_info({:scan_done, user, {:ok, findings}}, %{screen: :scanning, user: user} = state) do
    {:noreply, %{state | screen: :results, findings: findings, selected: 0}}
  end

  def handle_info({:scan_done, user, {:error, reason}}, %{screen: :scanning, user: user} = state) do
    {:noreply, %{state | screen: :home, error: format_error(reason)}}
  end

  # Messages périmés (scan annulé) ou inconnus
  def handle_info(_msg, state), do: {:noreply, state}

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
        parent = self()
        {:ok, _} = Task.start(fn -> send(parent, {:scan_done, user, Scanner.run(user)}) end)
        {:noreply, %{state | screen: :scanning, user: user, error: nil}}
    end
  end

  defp valid_username?(user), do: Regex.match?(~r/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,38})$/, user)
  defp format_error(:not_found), do: "Utilisateur introuvable."
  defp format_error(:rate_limited), do: "Limite de l'API atteinte. Définis GITHUB_TOKEN."
  defp format_error(other), do: "Erreur : #{inspect(other)}"

  # -- vues ---------------------------------------------------------------

  defp body_widgets(%{screen: :home} = state, body) do
    [input_rect, status_rect] = Layout.split(body, :vertical, [{:length, 3}, {:min, 0}])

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
      {status, status_rect}
    ]
  end

  defp body_widgets(%{screen: :scanning} = state, body) do
    [
      {%Paragraph{
         text: "\n  Scan de @#{state.user} en cours…",
         style: %Style{fg: :yellow},
         block: block(" Scan ", :dark_gray)
       }, body}
    ]
  end

  defp body_widgets(%{screen: :results, findings: []} = state, body) do
    [
      {%Paragraph{
         text: "\n  Aucune fuite détectée pour @#{state.user}.",
         style: %Style{fg: :green, modifiers: [:bold]},
         block: block(" Résultats ", :green)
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

  # Niveau 2 : les dépôts de la fuite
  defp body_widgets(%{screen: :repos} = state, body) do
    groups = repo_groups(state)
    {_repo, occs} = current_repo(state)

    split_view(
      body,
      list(
        Enum.map(groups, fn {repo, o} -> "#{repo} (#{length(o)})" end),
        state.repo_selected,
        " Dépôts (#{length(groups)}) · #{email_of(current_finding(state))} "
      ),
      detail(Enum.map_join(occs, "\n", &("  " <> commit_line(&1))), " Commits ")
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
          lines = Enum.map_join(groups, "\n", fn {repo, o} -> "    #{repo} (#{length(o)})" end)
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
    """
  end

  defp commit_line(c), do: "#{short_sha(c.sha)}  #{short_date(c.date)}  #{c.message}"

  defp short_sha(sha), do: String.slice(sha, 0, 7)
  defp short_date(nil), do: "          "
  defp short_date(date), do: String.slice(date, 0, 10)

  defp roles_label([:author, :committer]), do: "auteur et committer"
  defp roles_label([:author]), do: "auteur"
  defp roles_label([:committer]), do: "committer"

  defp email_of(%{title: "Email exposé : " <> email}), do: email
  defp email_of(%{title: title}), do: title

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

  defp footer_widget(state), do: %Paragraph{text: "  " <> footer_text(state), style: @dim}

  defp footer_text(%{screen: :home}), do: "Entrée scanner · Esc quitter"
  defp footer_text(%{screen: :scanning}), do: "Esc annuler"
  defp footer_text(%{screen: :results, findings: []}), do: "Esc retour · q quitter"

  defp footer_text(%{screen: :results}),
    do: "↑/↓ naviguer · Entrée dépôts · Esc retour · q quitter"

  defp footer_text(%{screen: :repos}),
    do: "↑/↓ naviguer · Entrée commits · Esc retour · q quitter"

  defp footer_text(%{screen: :commits}),
    do: "↑/↓ naviguer · o ouvrir dans le navigateur · Esc retour · q quitter"

  defp block(title, color) do
    %Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: color}
    }
  end
end
