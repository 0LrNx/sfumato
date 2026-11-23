defmodule Sfumato.Cmd do
  @moduledoc """
  Lance une commande externe avec une durée maximale.

  `System.cmd/3` attend indéfiniment : une commande git bloquée (fenêtre
  d'identifiants cachée, réseau figé) gèlerait la correction. Ici, passé le
  délai, le processus et ses enfants sont tués.
  """

  @doc """
  Comme `System.cmd/3` (stderr fusionné dans la sortie), avec `:timeout` en
  ms (défaut 10 min). Renvoie `{sortie, code}`, `{sortie, :timeout}` si le
  délai est dépassé, ou `{message, :not_found}` si la commande n'existe pas.

  Autres options :
    * `:input` : données écrites sur l'entrée standard. Elle n'est jamais
      fermée : la commande doit s'arrêter d'elle-même (ex. : `done` de
      `git fast-import`) ;
    * `:stderr_to_stdout` (défaut `true`) : `false` pour une sortie qui doit
      rester exploitable telle quelle.
  """
  @spec run(String.t(), [String.t()], keyword()) ::
          {String.t(), non_neg_integer() | :timeout | :not_found}
  def run(cmd, args, opts \\ []) do
    case System.find_executable(cmd) do
      nil -> {"#{cmd} introuvable", :not_found}
      exe -> spawn_and_wait(exe, args, opts)
    end
  end

  @doc "Tue un processus système et ses enfants."
  @spec kill(non_neg_integer()) :: :ok
  def kill(os_pid) do
    case :os.type() do
      {:win32, _} ->
        System.cmd("taskkill", ["/PID", "#{os_pid}", "/T", "/F"], stderr_to_stdout: true)

      _ ->
        System.cmd("kill", ["-9", "#{os_pid}"], stderr_to_stdout: true)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp spawn_and_wait(exe, args, opts) do
    port_opts =
      [:binary, :exit_status, :hide, args: args] ++
        if(Keyword.get(opts, :stderr_to_stdout, true), do: [:stderr_to_stdout], else: []) ++
        if(dir = opts[:cd], do: [cd: dir], else: []) ++
        if(env = opts[:env], do: [env: Enum.map(env, &env_entry/1)], else: [])

    port = Port.open({:spawn_executable, exe}, port_opts)
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    if input = opts[:input], do: Port.command(port, input)

    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, :timer.minutes(10))

    collect(port, os_pid, deadline, [])
  end

  defp collect(port, os_pid, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, os_pid, deadline, [acc | data])
      {^port, {:exit_status, status}} -> {IO.iodata_to_binary(acc), status}
    after
      remaining ->
        kill(os_pid)
        if Port.info(port), do: Port.close(port)
        flush(port)
        {IO.iodata_to_binary(acc), :timeout}
    end
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  defp env_entry({k, v}), do: {String.to_charlist(k), String.to_charlist(v)}
end
