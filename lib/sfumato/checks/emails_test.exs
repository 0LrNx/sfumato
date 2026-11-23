defmodule Sfumato.Checks.EmailsTest do
  use ExUnit.Case, async: true

  alias Sfumato.Checks.Emails

  defp commit(author, committer \\ nil) do
    %{
      "commit" => %{
        "author" => %{"email" => author},
        "committer" => %{"email" => committer || author}
      }
    }
  end

  test "extrait les emails d'auteur et de committer" do
    commits = [commit("Moi@Example.com", "ci@example.org")]
    assert Emails.extract_emails(commits) == ["moi@example.com", "ci@example.org"]
  end

  test "ignore les adresses noreply GitHub" do
    commits = [commit("123+moi@users.noreply.github.com", "noreply@github.com")]
    assert Emails.extract_emails(commits) == []
  end

  test "ignore les emails absents ou vides" do
    commits = [%{"commit" => %{"author" => nil, "committer" => %{"email" => ""}}}]
    assert Emails.extract_emails(commits) == []
  end
end
