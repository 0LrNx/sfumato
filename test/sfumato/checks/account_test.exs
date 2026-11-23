defmodule Sfumato.Checks.AccountTest do
  use ExUnit.Case, async: true

  alias Sfumato.Checks.Account

  test "extrait les emails des clés GPG et de leurs sous-clés, hors noreply" do
    keys = [
      %{
        "emails" => [%{"email" => "Perso@Ex.com"}, %{"email" => "1+moi@users.noreply.github.com"}],
        "subkeys" => [%{"emails" => [%{"email" => "travail@ex.fr"}]}]
      },
      %{"emails" => [%{"email" => "perso@ex.com"}], "subkeys" => nil},
      %{"emails" => nil}
    ]

    assert Account.gpg_emails(keys) == ["perso@ex.com", "travail@ex.fr"]
  end
end
