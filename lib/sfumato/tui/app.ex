defmodule Sfumato.TUI.App do
  @moduledoc """
  TUI principal (runtime callback d'ExRatatui).

  Écrans : `:home` (saisie du pseudo) -> `:scanning` -> `:results`.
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
       selected: 0,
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
      {footer_widget(state.screen), footer}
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

  # Résultats
  defp on_key(:results, %Event.Key{code: "q"}, state), do: {:stop, state}
  defp on_key(:results, %Event.Key{code: "esc"}, state), do: {:noreply, %{state | screen: :home}}

  defp on_key(:results, %Event.Key{code: code}, state) when code in ["up", "k"],
    do: {:noreply, %{state | selected: max(state.selected - 1, 0)}}

  defp on_key(:results, %Event.Key{code: code}, state) when code in ["down", "j"] do
    last = max(length(state.findings) - 1, 0)
    {:noreply, %{state | selected: min(state.selected + 1, last)}}
  end

  defp on_key(:results, _key, state), do: {:noreply, state}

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
          %Paragraph{
            text: "\n  Entre un pseudo GitHub puis appuie sur Entrée.",
            style: %Style{fg: :dark_gray}
          }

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

  defp body_widgets(%{screen: :results} = state, body) do
    [list_rect, detail_rect] =
      Layout.split(body, :horizontal, [{:percentage, 40}, {:percentage, 60}])

    selected = Enum.at(state.findings, state.selected)

    [
      {%ListWidget{
         items: Enum.map(state.findings, &list_label/1),
         selected: state.selected,
         highlight_symbol: "› ",
         highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
         block: block(" Fuites (#{length(state.findings)}) ", :yellow)
       }, list_rect},
      {%Paragraph{text: detail_text(selected), block: block(" Détail ", :dark_gray)}, detail_rect}
    ]
  end

  defp list_label(f), do: "[#{severity_label(f.severity)}] #{f.title}"

  defp detail_text(f) do
    "\n  #{f.title}\n\n  #{f.detail}\n\n  Correction :\n  #{f.fix}"
  end

  defp severity_label(:high), do: "ÉLEVÉ"
  defp severity_label(:medium), do: "MOYEN"
  defp severity_label(:low), do: "FAIBLE"

  defp header_widget(state) do
    target = if state.user, do: " · @#{state.user}", else: ""

    %Paragraph{
      text: "  sfumato · audit d'empreinte GitHub#{target}",
      style: %Style{fg: :cyan, modifiers: [:bold]},
      block: %Block{borders: [:all], border_type: :rounded, border_style: %Style{fg: :dark_gray}}
    }
  end

  defp footer_widget(:home),
    do: %Paragraph{text: "  Entrée scanner · Esc quitter", style: %Style{fg: :dark_gray}}

  defp footer_widget(:scanning),
    do: %Paragraph{text: "  Esc annuler", style: %Style{fg: :dark_gray}}

  defp footer_widget(:results),
    do: %Paragraph{text: "  ↑/↓ naviguer · Esc retour · q quitter", style: %Style{fg: :dark_gray}}

  defp block(title, color) do
    %Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: color}
    }
  end
end
