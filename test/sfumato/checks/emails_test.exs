defmodule Sfumato.Checks.EmailsTest do
  use ExUnit.Case, async: true

  alias Sfumato.Checks.Emails

  defp api_commit(author, committer \\ nil) do
    %{
      "sha" => "abc1234def",
      "html_url" => "https://github.com/moi/projet/commit/abc1234def",
      "commit" => %{
        "message" => "Corrige le parseur\n\nDétails sur plusieurs lignes.",
        "author" => %{"name" => "Moi", "email" => author, "date" => "2025-03-01T10:00:00Z"},
        "committer" => %{"name" => "CI", "email" => committer || author}
      }
    }
  end

  defp known(emails), do: MapSet.new(emails)

  describe "drop_cloned/2" do
    test "écarte les résultats de l'API des dépôts clonés (casse ignorée)" do
      stale = Emails.from_api(api_commit("moi@example.com"), "Moi/Projet")
      external = Emails.from_api(api_commit("moi@example.com"), "autre/lib")

      assert Emails.drop_cloned([stale, external], MapSet.new(["moi/projet"])) ==
               {[external], 1}
    end
  end

  describe "extract_occurrences/2" do
    test "garde le dépôt, le commit, le rôle et l'emplacement" do
      records = [Emails.from_api(api_commit("Moi@Example.com", "ci@example.org"), "moi/projet")]

      assert [{"moi@example.com", occ}] =
               Emails.extract_occurrences(records, known(["moi@example.com"]))

      assert occ == %{
               repo: "moi/projet",
               sha: "abc1234def",
               url: "https://github.com/moi/projet/commit/abc1234def",
               date: "2025-03-01T10:00:00Z",
               message: "Corrige le parseur",
               roles: [:author],
               location: :history,
               private: false,
               managed: false
             }
    end

    test "garde la visibilité privée du dépôt" do
      record =
        api_commit("moi@example.com", "ci@example.org")
        |> Emails.from_api("moi/secret")
        |> Map.put(:private, true)

      assert [{_, %{private: true}}] =
               Emails.extract_occurrences([record], known(["moi@example.com"]))
    end

    test "ignore les emails qui ne sont pas rattachés au compte" do
      records = [Emails.from_api(api_commit("autre@ex.org"), "moi/projet")]
      assert Emails.extract_occurrences(records, known(["moi@example.com"])) == []
    end

    test "un même email auteur et committer donne une seule occurrence" do
      records = [Emails.from_api(api_commit("moi@example.com"), "moi/projet")]

      assert [{"moi@example.com", %{roles: [:author, :committer]}}] =
               Emails.extract_occurrences(records, known(["moi@example.com"]))
    end

    test "un commit vu par plusieurs sources n'est gardé qu'une fois, la première" do
      git = %{
        Emails.from_api(api_commit("moi@example.com"), "moi/projet")
        | location: :pull_request
      }

      api = Emails.from_api(api_commit("moi@example.com"), "moi/projet")

      assert [{_, %{location: :pull_request}}] =
               Emails.extract_occurrences([git, api], known(["moi@example.com"]))
    end

    test "ignore les adresses noreply GitHub, même si on les lui passe" do
      records = [
        Emails.from_api(
          api_commit("123+moi@users.noreply.github.com", "noreply@github.com"),
          "x/y"
        )
      ]

      all = known(["123+moi@users.noreply.github.com", "noreply@github.com"])
      assert Emails.extract_occurrences(records, all) == []
    end

    test "supporte un commit sans message, url ni auteur" do
      item = %{"sha" => "f00", "commit" => %{"committer" => %{"email" => "a@b.fr"}}}

      assert [{"a@b.fr", %{message: "", url: nil, date: nil, roles: [:committer]}}] =
               Emails.extract_occurrences([Emails.from_api(item, "x/y")], known(["a@b.fr"]))
    end
  end

  describe "known_emails/4" do
    defp git_record(
           name,
           email,
           committer_name \\ "GitHub",
           committer_email \\ "noreply@github.com"
         ) do
      %{
        author_name: name,
        author_email: email,
        committer_name: committer_name,
        committer_email: committer_email
      }
    end

    test "réunit emails liés, manifestes, profil et commits signés de son nom" do
      git = [
        git_record("Lukian B.", "Perso@Ex.com"),
        git_record("moi", "login@ex.com"),
        git_record("Quelqu'un", "autre@ex.org"),
        git_record("bot", "bot@ex.org", "Lukian B.", "ci-perso@ex.com")
      ]

      profile = %{"login" => "Moi", "name" => "Lukian B.", "email" => "public@ex.com"}
      manifests = [%{"emails" => ["ancien@ex.com"]}, %{"emails" => nil}]

      assert Emails.known_emails(["lie@ex.com", nil], git, profile, manifests) ==
               MapSet.new([
                 "lie@ex.com",
                 "perso@ex.com",
                 "login@ex.com",
                 "ci-perso@ex.com",
                 "ancien@ex.com",
                 "public@ex.com"
               ])
    end

    test "un profil sans nom ni email ne rattache que par le login" do
      git = [git_record("", "vide@ex.com"), git_record("moi", "login@ex.com")]
      profile = %{"login" => "moi", "name" => nil, "email" => nil}

      assert Emails.known_emails([], git, profile, []) == MapSet.new(["login@ex.com"])
    end
  end
end
