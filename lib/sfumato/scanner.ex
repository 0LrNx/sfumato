defmodule Sfumato.Scanner do
  @moduledoc """
  Lance tous les checks en parallèle et agrège findings et couverture.

  Un check qui échoue ou dépasse le délai n'interrompt pas le scan : il est
  signalé comme vérification incomplète.
  """

  alias Sfumato.Finding

  @checks [Sfumato.Checks.Emails, Sfumato.Checks.Account, Sfumato.Checks.StaleCommits]

  # Cloner l'historique de nombreux dépôts peut prendre du temps.
  @timeout :timer.minutes(20)

  @doc """
  Scanne `user`. Renvoie les findings triés par gravité décroissante et les
  notes de couverture. Les problèmes de couverture deviennent un finding
  `:coverage`.
  """
  @spec run(String.t(), [module()]) :: {:ok, [Finding.t()], [String.t()]}
  def run(user, checks \\ @checks) do
    results =
      checks
      |> Task.async_stream(&safe_run(&1, user), timeout: @timeout, on_timeout: :kill_task)
      |> Enum.zip(checks)
      |> Enum.map(fn
        {{:ok, {:ok, findings, coverage}}, _check} -> {findings, coverage}
        {{:ok, {:error, reason}}, check} -> failed(check, reason)
        {{:exit, reason}, check} -> failed(check, reason)
      end)

    findings = Enum.flat_map(results, &elem(&1, 0))
    notes = Enum.flat_map(results, &elem(&1, 1).notes)
    problems = Enum.flat_map(results, &elem(&1, 1).problems)

    findings = findings ++ incomplete(problems)
    {:ok, Enum.sort_by(findings, &severity_rank(&1.severity)), notes}
  end

  defp safe_run(check, user) do
    check.run(user)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp failed(check, reason),
    do: {[], %{notes: [], problems: ["#{check.name()} : échec (#{format(reason)})"]}}

  defp incomplete([]), do: []

  defp incomplete(problems) do
    [
      %Finding{
        check: :coverage,
        severity: :medium,
        title: "Vérification incomplète (#{length(problems)} point(s))",
        detail:
          "Ces vérifications n'ont pas pu aller au bout : l'absence de fuite " <>
            "n'est donc pas garantie.\n\n" <> Enum.map_join(problems, "\n", &"  - #{&1}"),
        fix:
          "Si c'est la limite de l'API GitHub : relance le scan après l'heure indiquée " <>
            "(rien n'est bloqué, le quota se recharge tout seul). Sans connexion, la limite " <>
            "est de 60 requêtes/heure : connecte-toi depuis l'accueil (Tab) pour passer à 5000."
      }
    ]
  end

  defp format(:timeout), do: "délai dépassé"
  defp format(reason), do: Sfumato.GitHub.Client.describe_error(reason)

  defp severity_rank(:high), do: 0
  defp severity_rank(:medium), do: 1
  defp severity_rank(:low), do: 2
end
