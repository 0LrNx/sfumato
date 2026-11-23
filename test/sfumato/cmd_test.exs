defmodule Sfumato.CmdTest do
  use ExUnit.Case, async: true

  alias Sfumato.Cmd

  test "renvoie la sortie (stderr compris) et le code de retour" do
    assert {out, 0} = Cmd.run("git", ["--version"])
    assert out =~ "git version"

    assert {out, code} = Cmd.run("git", ["commande-inexistante"])
    assert code != 0
    assert out =~ "commande-inexistante"
  end

  test "respecte le dossier et l'environnement donnés" do
    dir = System.tmp_dir!()
    assert {out, 0} = Cmd.run("git", ["config", "--get", "sfumato.test"], cd: dir, env: env())
    assert String.trim(out) == "ok"
  end

  test "tue une commande qui dépasse le délai" do
    # git attend indéfiniment des données sur l'entrée standard.
    started = System.monotonic_time(:millisecond)
    assert {_out, :timeout} = Cmd.run("git", ["hash-object", "--stdin"], timeout: 500)
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "commande introuvable" do
    assert {_msg, :not_found} = Cmd.run("sfumato-commande-absente", [])
  end

  defp env,
    do: [
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "sfumato.test"},
      {"GIT_CONFIG_VALUE_0", "ok"}
    ]
end
