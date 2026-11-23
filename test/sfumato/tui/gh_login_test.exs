defmodule Sfumato.TUI.GhLoginTest do
  use ExUnit.Case, async: true

  alias Sfumato.TUI.GhLogin

  test "lit le code et l'adresse dans la sortie de gh, même découpée" do
    assert GhLogin.parse("") == %{code: nil, url: nil}

    partial = "\n! One-time code (AB12-CD34) copied to clipboard\n"
    assert GhLogin.parse(partial) == %{code: "AB12-CD34", url: nil}

    full =
      partial <>
        "Open this URL to continue in your web browser: https://github.com/login/device\n"

    assert GhLogin.parse(full) == %{code: "AB12-CD34", url: "https://github.com/login/device"}
  end
end
