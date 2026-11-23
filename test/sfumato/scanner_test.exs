defmodule Sfumato.ScannerTest do
  use ExUnit.Case, async: true

  alias Sfumato.{Finding, Scanner}

  defmodule Complet do
    def name, do: :complet

    def run(_user) do
      {:ok, [%Finding{check: :complet, severity: :low, title: "faible"}],
       %{notes: ["note A"], problems: []}}
    end
  end

  defmodule Partiel do
    def name, do: :partiel

    def run(_user) do
      {:ok, [%Finding{check: :partiel, severity: :high, title: "élevé"}],
       %{notes: ["note B"], problems: ["source X : limite de l'API GitHub atteinte"]}}
    end
  end

  defmodule EnErreur do
    def name, do: :en_erreur
    def run(_user), do: {:error, {:rate_limited, ~U[2026-11-23 14:05:00Z]}}
  end

  defmodule Plante do
    def name, do: :plante
    def run(_user), do: raise("boum")
  end

  test "agrège findings et notes, triés par sévérité" do
    assert {:ok, [%{title: "faible"}], ["note A"]} = Scanner.run("moi", [Complet])
  end

  test "un problème de couverture devient un finding : jamais « aucune fuite » à tort" do
    {:ok, findings, notes} = Scanner.run("moi", [Complet, Partiel, EnErreur, Plante])

    assert notes == ["note A", "note B"]
    assert [%{title: "élevé"}, %{check: :coverage} = incomplete, %{title: "faible"}] = findings
    assert incomplete.title =~ "3 point(s)"
    assert incomplete.detail =~ "source X"

    assert incomplete.detail =~
             ~r/en_erreur : échec \(limite de l'API GitHub atteinte, réessaie après \d\d:\d\d\)/

    assert incomplete.detail =~ "plante : échec (boum)"
  end
end
