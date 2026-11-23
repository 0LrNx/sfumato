defmodule Sfumato.Scanner do
  @moduledoc "Lance tous les checks en parallèle et agrège les résultats."

  @checks [Sfumato.Checks.Emails]

  @spec run(String.t()) :: {:ok, [Sfumato.Finding.t()]} | {:error, term()}
  def run(user) do
    results =
      @checks
      |> Task.async_stream(& &1.run(user), timeout: 60_000, on_timeout: :kill_task)
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> {:error, reason}
      end)

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil ->
        findings = for {:ok, list} <- results, f <- list, do: f
        {:ok, Enum.sort_by(findings, &severity_rank(&1.severity))}

      error ->
        error
    end
  end

  defp severity_rank(:high), do: 0
  defp severity_rank(:medium), do: 1
  defp severity_rank(:low), do: 2
end
