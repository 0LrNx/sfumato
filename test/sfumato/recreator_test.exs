defmodule Sfumato.RecreatorTest do
  use ExUnit.Case, async: true

  import Sfumato.GitFixture

  alias Sfumato.{FakeGitHub, Recreator}

  @noreply "1+moi@users.noreply.github.com"
  @old "moi/projet-sfumato-old"

  setup do
    root = tmp_dir!("sfumato-recreate")
    src = Path.join(root, "src")
    git!(["init", "-q", "-b", "main", src])
    old_sha = commit!(src, "moi@example.com", "c1")
    commit!(src, "autre@ex.org", "c2")
    git!(src, ["tag", "v1"])

    remotes = Path.join(root, "remotes")
    File.mkdir_p!(remotes)
    git!(["clone", "-q", "--bare", src, Path.join(remotes, "moi__projet.git")])

    url = fn id -> Path.join(remotes, String.replace(id, "/", "__") <> ".git") end
    %{root: root, url: url, old_sha: old_sha}
  end

  defp info(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => 1,
        "node_id" => "R_old",
        "name" => "projet",
        "full_name" => "moi/projet",
        "owner" => %{"login" => "moi", "type" => "User"},
        "private" => false,
        "fork" => false,
        "forks_count" => 0,
        "permissions" => %{"admin" => true},
        "has_wiki" => false,
        "default_branch" => "main",
        "topics" => ["elixir"],
        "description" => "Un projet",
        "stargazers_count" => 3
      },
      overrides
    )
  end

  # GitHub simulé : le renommage déplace le dépôt git, la création en
  # initialise un vide, la suppression l'efface.
  defp github(ctx, opts \\ []) do
    repo_info = Keyword.get(opts, :info, info())
    create_git? = Keyword.get(opts, :create_git?, true)
    Process.put(:deleted_old, false)

    fn
      :get, "/repos/moi/projet", _ ->
        {:ok, repo_info}

      :get, "/repos/" <> @old, _ ->
        if Process.get(:deleted_old) or not File.exists?(ctx.url.(@old)),
          do: {:error, :not_found},
          else: {:ok, %{}}

      :patch, "/repos/moi/projet", %{name: new_name} ->
        File.rename!(ctx.url.("moi/projet"), ctx.url.("moi/" <> new_name))
        {:ok, %{}}

      :patch, "/repos/" <> @old, %{name: name} ->
        File.rename!(ctx.url.(@old), ctx.url.("moi/" <> name))
        {:ok, %{}}

      :post, "/user/repos", %{"name" => "projet"} ->
        if create_git?, do: git!(["init", "-q", "--bare", ctx.url.("moi/projet")])
        {:ok, %{"node_id" => "R_new", "full_name" => "moi/projet"}}

      :delete, "/repos/" <> @old, _ ->
        Process.put(:deleted_old, true)
        File.rm_rf!(ctx.url.(@old))
        {:ok, nil}

      :get_all, "/repos/moi/projet-sfumato-old/labels", _ ->
        {:ok, [%{"name" => "bug", "color" => "ff0000", "description" => nil}]}

      :get_all, "/repos/moi/projet-sfumato-old/issues", _ ->
        {:ok,
         [
           %{"number" => 2, "node_id" => "PR2", "pull_request" => %{}},
           %{"number" => 1, "node_id" => "I1"}
         ]}

      :get_all, "/repos/moi/projet-sfumato-old/pulls", _ ->
        {:ok,
         [
           %{
             "number" => 2,
             "title" => "Ajoute X",
             "state" => "closed",
             "merged_at" => "2025-01-02T00:00:00Z",
             "created_at" => "2025-01-01T00:00:00Z",
             "body" => "Description de la PR",
             "user" => %{"login" => "contrib"},
             "head" => %{"label" => "contrib:x", "ref" => "x", "repo" => %{"id" => 9}},
             "base" => %{"ref" => "main"}
           }
         ]}

      :get_all, "/repos/moi/projet-sfumato-old/issues/2/comments", _ ->
        {:ok,
         [%{"user" => %{"login" => "moi"}, "body" => "Merci !", "created_at" => "2025-01-02"}]}

      :post, "/repos/moi/projet/issues", _ ->
        {:ok, %{"number" => 3}}

      :get, "/repos/moi/projet/commits/" <> _, _ ->
        {:error, :not_found}

      :get_all, _, _ ->
        {:ok, []}

      _method, _path, _body ->
        {:ok, %{}}
    end
  end

  defp run(ctx, opts \\ []) do
    Recreator.run(
      "moi/projet",
      ["moi@example.com"],
      @noreply,
      [
        api: FakeGitHub,
        backup_root: Path.join(ctx.root, "backups"),
        remote_url: ctx.url,
        auth_env: [],
        pause: 0,
        old_shas: [ctx.old_sha]
      ] ++ opts
    )
  end

  test "recrée le dépôt corrigé, migre issues et PR, puis supprime l'ancien", ctx do
    FakeGitHub.setup(github(ctx))
    steps = self()

    assert {:ok, report} = run(ctx, notify: &send(steps, {:step, &1}))

    for step <- [:inspect, :backup, :rewrite, :rename, :create, :push, :migrate, :delete, :verify],
        do: assert_received({:step, ^step})

    assert report.deleted
    assert report.problems == []
    assert report.counts[:issues] == 1
    assert report.counts[:pulls_archived] == 1
    assert report.counts[:verified] == 1
    assert File.read!(report.report_path) =~ "Ancien dépôt supprimé"

    # Nouveau dépôt : historique corrigé, tags compris.
    log = git!(ctx.url.("moi/projet"), ["log", "--all", "--format=%ae"])
    refute log =~ "moi@example.com"
    assert log =~ @noreply
    assert git!(ctx.url.("moi/projet"), ["tag"]) =~ "v1"
    refute File.exists?(ctx.url.(@old))

    calls = FakeGitHub.calls()

    # Même réglages, issue transférée vers le nouveau dépôt, PR archivée.
    assert {:post, "/user/repos", %{"description" => "Un projet", "private" => false}} =
             Enum.find(calls, &match?({:post, "/user/repos", _}, &1))

    assert {:graphql, "/graphql", %{issue: "I1", repo: "R_new"}} in calls

    assert {:post, "/repos/moi/projet/issues", archived} =
             Enum.find(calls, &match?({:post, "/repos/moi/projet/issues", _}, &1))

    assert archived.title == "[PR #2] Ajoute X"
    assert archived.body =~ "Description de la PR"
    # Mention neutralisée : personne n'est notifié de nouveau.
    assert archived.body =~ "**@​moi** (2025-01-02) :\n\nMerci !"

    assert {:patch, "/repos/moi/projet/issues/3", %{state: "closed", state_reason: "completed"}} in calls

    # La suppression n'arrive qu'après la migration.
    index = fn pred -> Enum.find_index(calls, pred) end

    assert index.(&match?({:delete, "/repos/" <> @old, _}, &1)) >
             index.(&match?({:graphql, _, _}, &1))
  end

  test "neutralise les mentions sans toucher aux emails ni au code" do
    text = "@alice et @orga/equipe, voir moi@example.com et `@code`.\n@bob"
    z = "​"

    assert Recreator.silence_mentions(text) ==
             "@#{z}alice et @#{z}orga/equipe, voir moi@example.com et `@code`.
@#{z}bob"

    assert Recreator.silence_mentions(nil) == nil
  end

  test "refuse un dépôt public avec des forks, sans rien modifier", ctx do
    FakeGitHub.setup(github(ctx, info: info(%{"forks_count" => 2})))

    assert {:error, :inspect, message} = run(ctx)
    assert message =~ "2 fork(s)"
    refute Enum.any?(FakeGitHub.calls(), &(elem(&1, 0) in [:patch, :post, :delete]))
  end

  test "si le push échoue, remet l'ancien dépôt en place", ctx do
    FakeGitHub.setup(github(ctx, create_git?: false))

    assert {:error, :push, message} = run(ctx)
    assert message =~ "l'ancien dépôt a repris son nom"

    # Ancien dépôt intact, à son nom d'origine.
    assert git!(ctx.url.("moi/projet"), ["log", "--all", "--format=%ae"]) =~ "moi@example.com"
    refute File.exists?(ctx.url.(@old))
    assert {:delete, "/repos/moi/projet", nil} in FakeGitHub.calls()
  end

  test "garde l'ancien dépôt en privé si une issue n'a pas pu être transférée", ctx do
    base = github(ctx)

    FakeGitHub.setup(fn
      :graphql, _, _ -> {:error, "transfert refusé"}
      method, path, body -> base.(method, path, body)
    end)

    assert {:ok, report} = run(ctx)
    refute report.deleted
    assert Enum.any?(report.problems, &(&1 =~ "issue #1 non transférée"))
    assert {:patch, "/repos/" <> @old, %{private: true}} in FakeGitHub.calls()
    refute Enum.any?(FakeGitHub.calls(), &match?({:delete, "/repos/" <> @old, _}, &1))
  end
end
