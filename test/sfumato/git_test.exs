defmodule Sfumato.GitTest do
  use ExUnit.Case, async: true

  import Sfumato.GitFixture

  alias Sfumato.Git

  test "lit tout l'historique et repère les commits qui ne vivent que dans une PR" do
    root = tmp_dir!("sfumato-git")
    src = Path.join(root, "src")
    remote = Path.join(root, "remote.git")

    git!(["init", "-q", "-b", "main", src])
    main = commit!(src, "Moi@Example.com", "sur main\n\ncorps ignoré")
    git!(src, ["tag", "v1"])
    git!(src, ["checkout", "-q", "-b", "feature"])
    pr = commit!(src, "moi@example.com", "seulement dans la PR", committer: "ci@ex.org")
    git!(["clone", "-q", "--bare", src, remote])

    # Comme sur GitHub : la PR vit dans refs/pull/*, la branche est supprimée.
    git!(remote, ["update-ref", "refs/pull/1/head", pr])
    git!(remote, ["branch", "-D", "feature"])

    assert {:ok, commits} = Git.history(remote)
    by_sha = Map.new(commits, &{&1.sha, &1})

    assert %{
             author_email: "Moi@Example.com",
             author_name: "Moi",
             message: "sur main",
             location: :history
           } = by_sha[main]

    assert %{committer_email: "ci@ex.org", location: :pull_request} = by_sha[pr]
  end

  test "un dépôt vide n'est pas une erreur" do
    root = tmp_dir!("sfumato-git")
    remote = Path.join(root, "vide.git")
    git!(["init", "-q", "--bare", remote])

    assert {:ok, []} = Git.history(remote)
  end

  test "un dépôt introuvable renvoie la sortie de git" do
    root = tmp_dir!("sfumato-git")
    assert {:error, out} = Git.history(Path.join(root, "absent.git"))
    assert out != ""
  end
end
