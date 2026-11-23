defmodule Sfumato.BackupsTest do
  # Change le dossier courant : pas en parallèle.
  use ExUnit.Case, async: false

  import Sfumato.GitFixture

  alias Sfumato.Backups

  setup do
    dir = tmp_dir!("sfumato-backups-test")
    previous = File.cwd!()
    File.cd!(dir)
    on_exit(fn -> File.cd!(previous) end)
    %{dir: dir}
  end

  test "create/4 écrit un manifeste relu par manifests/1" do
    assert {:ok, dir} =
             Backups.create("Moi", ["a@ex.com"], "1+Moi@users.noreply.github.com", ["Moi/x"])

    assert String.starts_with?(dir, Backups.root())

    assert [%{"login" => "Moi", "emails" => ["a@ex.com"], "repos" => ["Moi/x"], "dir" => ^dir}] =
             Backups.manifests("moi")

    assert Backups.manifests("autre") == []
  end

  test "une sauvegarde sans manifeste retrouve ses dépôts et ses emails par le nom" do
    old = Path.join([Backups.root(), "20260101-000000"])
    src = tmp_dir!("sfumato-src")
    git!(["init", "-q", "-b", "main", src])
    commit!(src, "Perso@Ex.com", "à moi", name: "Lukian B.")
    commit!(src, "autre@ex.org", "pas à moi", name: "Autre")
    git!(["clone", "-q", "--mirror", src, Backups.repo_dir(old, "Moi/x")])
    # Dépôt d'un autre compte dans la même sauvegarde : ignoré.
    git!(["clone", "-q", "--mirror", src, Backups.repo_dir(old, "autre/y")])

    assert [%{"legacy" => true, "emails" => nil, "repos" => ["Moi/x"]}] = Backups.manifests("moi")

    assert [%{"emails" => ["perso@ex.com"]}] =
             Backups.resolved_manifests("moi", ["moi", "Lukian B."])
  end

  test "repo_dir/2 encode dépôts, wikis et gists" do
    assert Backups.repo_dir("/b", "moi/x") == "/b/moi__x.git"
    assert Backups.repo_dir("/b", "moi/x.wiki") == "/b/moi__x.wiki.git"
    assert Backups.repo_dir("/b", "gist:moi/abc") == "/b/gist__moi__abc.git"
  end
end
