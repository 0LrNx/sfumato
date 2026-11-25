defmodule Sfumato.RemediationTest do
  use ExUnit.Case, async: true

  alias Sfumato.{Finding, Remediation}

  defp finding(email, roles) do
    %Finding{
      check: :emails,
      severity: :high,
      title: "Email exposé : #{email}",
      subject: email,
      occurrences: [%{repo: "moi/x", sha: "1", url: nil, date: nil, message: "", roles: roles}]
    }
  end

  test "construit l'adresse noreply GitHub" do
    assert Remediation.noreply_email(123, "Moi") == "123+Moi@users.noreply.github.com"
  end

  test "un dépôt appartient à l'utilisateur sans tenir compte de la casse" do
    assert Remediation.owned?("Moi/projet", "moi")
    refute Remediation.owned?("autre/projet", "moi")
    refute Remediation.owned?("moi-org/projet", "moi")
  end

  test "le mailmap remplace les emails d'auteur et commente ceux vus seulement en committer" do
    findings = [
      finding("moi@example.com", [:author]),
      finding("ci@example.org", [:committer]),
      %Finding{check: :other, severity: :low, title: "Autre"}
    ]

    lines = String.split(Remediation.mailmap(findings, "1+moi@users.noreply.github.com"), "\n")

    assert "<1+moi@users.noreply.github.com> <moi@example.com>" in lines

    assert ("# À vérifier (vu seulement comme committer) : " <>
              "<1+moi@users.noreply.github.com> <ci@example.org>") in lines

    refute Enum.any?(lines, &String.contains?(&1, "Autre"))
  end

  test "le plan de correction ne garde que les emails d'auteur et les dépôts de l'utilisateur" do
    mine = %{
      finding("moi@example.com", [:author])
      | occurrences: [
          %{repo: "Moi/b", sha: "1", url: nil, date: nil, message: "", roles: [:author]},
          %{repo: "moi/a", sha: "2", url: nil, date: nil, message: "", roles: [:author]},
          %{repo: "moi/a", sha: "3", url: nil, date: nil, message: "", roles: [:author]},
          %{repo: "autre/c", sha: "4", url: nil, date: nil, message: "", roles: [:author]}
        ]
    }

    ci = %{
      finding("ci@example.org", [:committer])
      | occurrences: [
          %{repo: "moi/z", sha: "5", url: nil, date: nil, message: "", roles: [:committer]}
        ]
    }

    assert Remediation.fix_plan([mine, ci], "moi") ==
             %{emails: ["moi@example.com"], repos: ["Moi/b", "moi/a"]}
  end

  test "le plan de recréation couvre PR, anciens commits, wikis et dépôts d'orga" do
    occ = fn repo, sha, location ->
      %{
        repo: repo,
        sha: sha,
        url: nil,
        date: nil,
        message: "",
        roles: [:author],
        location: location
      }
    end

    emails = %{
      finding("moi@example.com", [:author])
      | occurrences: [
          occ.("moi/a", "1", :pull_request),
          occ.("moi/b.wiki", "2", :history),
          occ.("gist:moi/123", "3", :history),
          occ.("autre/c", "4", :history)
        ]
    }

    stale = %Finding{
      check: :stale_commits,
      severity: :high,
      title: "Email encore servi",
      subject: "ancien@example.com",
      occurrences: [occ.("moi/a", "5", :stale)]
    }

    assert Remediation.recreate_plan([emails, stale], "moi") == %{
             emails: ["moi@example.com", "ancien@example.com"],
             # autre/c : peut-être une orga où l'utilisateur est admin ; le TUI
             # vérifie les droits via l'API.
             repos: ["autre/c", "moi/a", "moi/b"],
             old_shas: %{"autre/c" => ["4"], "moi/a" => ["1", "5"]},
             counts: %{"autre/c" => 1, "moi/a" => 2, "moi/b" => 1}
           }
  end

  test "les dépôts écartés de la recréation sont listés avec leur raison" do
    occ = fn repo, roles ->
      %{repo: repo, sha: "1", url: nil, date: nil, message: "", roles: roles}
      |> Map.put(:location, :pull_request)
    end

    mine = %{
      finding("moi@example.com", [:author])
      | occurrences: [occ.("moi/a", [:author]), occ.("autre/pr", [:author])]
    }

    ci = %{finding("ci@example.org", [:committer]) | occurrences: [occ.("moi/z", [:committer])]}

    assert [
             {"moi/z", "ci@example.org n'y est que committer" <> _}
           ] = Remediation.recreate_skipped([mine, ci], "moi")
  end

  test "les dépôts publics et privés où l'on est admin sont proposés à la recréation" do
    visibility = %{
      "moi/a" => :public,
      "moi/b" => :private,
      "moi/c" => :unknown,
      "orga/e" => {:not_admin, "orga"}
    }

    repos = ["moi/a", "moi/b", "moi/c", "moi/d", "orga/e"]
    assert Remediation.exposed_repos(repos, visibility) == ["moi/a", "moi/b"]
  end

  test "les commandes poussent branches et tags sans --mirror" do
    cmds = Remediation.repo_commands("moi/projet", "C:\\tmp\\mailmap.txt")

    assert cmds == [
             "git clone --mirror https://github.com/moi/projet.git",
             "cd projet.git",
             ~s(git filter-repo --mailmap "C:\\tmp\\mailmap.txt"),
             "git remote add origin https://github.com/moi/projet.git",
             "git push --force --all origin",
             "git push --force --tags origin"
           ]
  end
end
