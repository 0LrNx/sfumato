defmodule Sfumato do
  @moduledoc """
  Audit de l'empreinte OSINT d'un compte GitHub, en TUI.

  Lancer : `mix sfumato` (ou `iex -S mix` puis `Sfumato.run()`).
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
