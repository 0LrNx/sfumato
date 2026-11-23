defmodule Sfumato.TUI.GhLogin do
  @moduledoc """
  Connexion à GitHub via la CLI `gh`, pilotée depuis le TUI.

  Sans terminal interactif, `gh auth login --web` ne pose aucune question :
  il affiche un code à usage unique (et le copie dans le presse-papiers),
  l'adresse de validation, puis attend que l'utilisateur valide dans son
  navigateur. Le processus est lancé dans un port appartenant au processus
  du TUI, qui reçoit sa sortie et son code de retour en messages.
  """

  @args ~w(auth login --web --hostname github.com --git-protocol https --skip-ssh-key)

  @doc "Lance `gh auth login` ; le port envoie ses messages à l'appelant."
  @spec start() :: {:ok, port()} | {:error, :gh_missing}
  def start do
    case System.find_executable("gh") do
      nil ->
        {:error, :gh_missing}

      gh ->
        port =
          Port.open({:spawn_executable, gh}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            :hide,
            args: @args
          ])

        {:ok, port}
    end
  end

  @doc "Extrait le code et l'adresse de validation de la sortie de gh."
  @spec parse(String.t()) :: %{code: String.t() | nil, url: String.t() | nil}
  def parse(output) do
    %{
      code: capture(~r/\b([A-Z0-9]{4}-[A-Z0-9]{4})\b/, output),
      url: capture(~r{(https://github\.com/login/device\S*)}, output)
    }
  end

  @doc """
  Arrête gh (annulation). Fermer le port ne suffit pas toujours à tuer le
  processus : gh continuerait d'attendre la validation pendant 15 minutes.
  """
  @spec stop(port()) :: :ok
  def stop(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    if Port.info(port), do: Port.close(port)
    if os_pid, do: Sfumato.Cmd.kill(os_pid)
    :ok
  rescue
    _ -> :ok
  end

  defp capture(regex, text) do
    case Regex.run(regex, text) do
      [_, value] -> value
      nil -> nil
    end
  end
end
