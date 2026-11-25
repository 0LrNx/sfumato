defmodule Sfumato do
  @moduledoc """
  Audit de l'empreinte OSINT d'un compte GitHub, en TUI.

  Lancer : `mix sfumato` (ou `iex -S mix` puis `Sfumato.run()`).

  ## Architecture

  Détection :

    * `Sfumato.Scanner` lance les checks en parallèle et agrège leurs
      résultats ;
    * `Sfumato.Checks.*` (contrat : `Sfumato.Check`) produisent des
      `Sfumato.Finding` : emails dans les commits, emails du compte,
      anciens commits encore servis ;
    * `Sfumato.Git` lit l'historique complet d'un dépôt ;
      `Sfumato.GitHub.Client` parle à l'API ; `Sfumato.GitHub.Repo` gère les
      identifiants de dépôt, wiki et gist.

  Correction :

    * `Sfumato.Remediation` calcule ce qu'il faut corriger (pur, sans effet) ;
    * `Sfumato.Rewriter` réécrit les emails et pousse en force ;
    * `Sfumato.Recreator` recrée un dépôt pour effacer les anciens commits ;
    * `Sfumato.Backups` sauvegarde avant chaque correction ; les scans
      suivants relisent ces sauvegardes.

  Interface : `Sfumato.TUI.App`. `Sfumato.Cmd` lance les commandes externes
  avec un délai maximal.
  """

  @doc "Démarre le TUI et bloque jusqu'à sa fermeture."
  def run do
    {:ok, pid} = Sfumato.TUI.App.start_link(name: nil)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end
  end
end
