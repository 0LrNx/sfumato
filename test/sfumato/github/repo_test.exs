defmodule Sfumato.GitHub.RepoTest do
  use ExUnit.Case, async: true

  alias Sfumato.GitHub.Repo

  test "dépôt" do
    assert Repo.kind("moi/x") == :repo
    assert Repo.owner("moi/x") == "moi"
    assert Repo.remote_url("moi/x") == "https://github.com/moi/x.git"
    assert Repo.commit_url("moi/x", "abc") == "https://github.com/moi/x/commit/abc"
  end

  test "wiki" do
    assert Repo.kind("moi/x.wiki") == :wiki
    assert Repo.owner("moi/x.wiki") == "moi"
    assert Repo.remote_url("moi/x.wiki") == "https://github.com/moi/x.wiki.git"
    assert Repo.commit_url("moi/x.wiki", "abc") == nil
  end

  test "gist" do
    assert Repo.kind("gist:moi/abc123") == :gist
    assert Repo.owner("gist:moi/abc123") == "moi"
    assert Repo.remote_url("gist:moi/abc123") == "https://gist.github.com/abc123.git"
    assert Repo.commit_url("gist:moi/abc123", "f00") == "https://gist.github.com/moi/abc123/f00"
  end
end
