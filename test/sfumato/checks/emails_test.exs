defmodule Sfumato.Checks.EmailsTest do
  use ExUnit.Case, async: true

  alias Sfumato.Checks.Emails

  defp commit(author, committer \\ nil, extra \\ %{}) do
    Map.merge(
      %{
        "sha" => "abc1234def",
        "html_url" => "https://github.com/moi/projet/commit/abc1234def",
        "commit" => %{
          "message" => "Corrige le parseur\n\nDétails sur plusieurs lignes.",
          "author" => %{"email" => author, "date" => "2025-03-01T10:00:00Z"},
          "committer" => %{"email" => committer || author}
        }
      },
      extra
    )
  end

  defp emails(pairs), do: Enum.map(pairs, &elem(&1, 0))

  test "extrait les emails d'auteur et de committer" do
    commits = [commit("Moi@Example.com", "ci@example.org")]

    assert Enum.sort(emails(Emails.extract_occurrences(commits, "moi/projet"))) ==
             ["ci@example.org", "moi@example.com"]
  end

  test "garde le dépôt, le commit et le rôle de chaque occurrence" do
    [{"moi@example.com", occ}, {"ci@example.org", ci}] =
      [commit("moi@example.com", "ci@example.org")]
      |> Emails.extract_occurrences("moi/projet")
      |> Enum.sort_by(&elem(&1, 0), :desc)

    assert occ == %{
             repo: "moi/projet",
             sha: "abc1234def",
             url: "https://github.com/moi/projet/commit/abc1234def",
             date: "2025-03-01T10:00:00Z",
             message: "Corrige le parseur",
             roles: [:author]
           }

    assert ci.roles == [:committer]
  end

  test "un même email auteur et committer donne une seule occurrence" do
    assert [{"moi@example.com", %{roles: [:author, :committer]}}] =
             Emails.extract_occurrences([commit("moi@example.com")], "moi/projet")
  end

  test "ignore les adresses noreply GitHub" do
    commits = [commit("123+moi@users.noreply.github.com", "noreply@github.com")]
    assert Emails.extract_occurrences(commits, "moi/projet") == []
  end

  test "ignore les emails absents ou vides" do
    commits = [%{"commit" => %{"author" => nil, "committer" => %{"email" => ""}}}]
    assert Emails.extract_occurrences(commits, "moi/projet") == []
  end

  test "supporte un commit sans message ni url" do
    c = %{"sha" => "f00", "commit" => %{"author" => %{"email" => "a@b.fr"}}}

    assert [{"a@b.fr", %{message: "", url: nil, date: nil, sha: "f00"}}] =
             Emails.extract_occurrences([c], "x/y")
  end
end
