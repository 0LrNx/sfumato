defmodule Sfumato.RewriterTest do
  use ExUnit.Case, async: true

  alias Sfumato.Rewriter

  @noreply "1+moi@users.noreply.github.com"

  describe "rewrite_stream/3" do
    test "remplace les emails des en-têtes, casse ignorée, sans toucher aux messages" do
      message = "fix\nauthor X <moi@example.com> 1 +0000\n"

      stream =
        "commit refs/heads/main\nmark :1\n" <>
          "author Moi <Moi@Example.com> 1700000000 +0100\n" <>
          "committer CI <ci@ex.org> 1700000000 +0100\n" <>
          "data #{byte_size(message)}\n#{message}\n" <>
          "tag v1\nfrom :1\ntagger Moi <moi@example.com> 1700000000 +0100\ndata 0\n\ndone\n"

      {out, n} = Rewriter.rewrite_stream(stream, ["moi@example.com"], @noreply)
      out = IO.iodata_to_binary(out)

      assert n == 2
      assert out =~ "author Moi <#{@noreply}> 1700000000 +0100\n"
      assert out =~ "committer CI <ci@ex.org> 1700000000 +0100\n"
      assert out =~ "tagger Moi <#{@noreply}> 1700000000 +0100\n"
      # La ligne « author » dans le message est du contenu : intacte.
      assert out =~ message
      assert byte_size(out) == byte_size(stream) + 2 * (byte_size(@noreply) - 15)
    end

    test "rien à changer" do
      stream = "commit refs/heads/main\nauthor A <a@b.c> 1 +0000\ndata 0\n\n"
      assert {out, 0} = Rewriter.rewrite_stream(stream, ["moi@example.com"], @noreply)
      assert IO.iodata_to_binary(out) == stream
    end
  end

  describe "run/4 sur de vrais dépôts git" do
    setup do
      root = Path.join(System.tmp_dir!(), "sfumato-test-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)

      src = Path.join(root, "src")
      remote = Path.join(root, "remote.git")
      git!(["init", "-q", "-b", "main", src])

      File.write!(Path.join(src, "a.txt"), "contenu\n")
      git!(["add", "a.txt"], src)
      commit!(src, "Moi@Example.com", "c1 moi")
      commit!(src, "autre@ex.org", "c2 autre")
      commit!(src, "moi@example.com", "c3 moi par la CI", committer: "ci@ex.org")

      git!(
        ["-c", "user.name=Moi", "-c", "user.email=moi@example.com", "tag", "-a", "v1", "-m", "t"],
        src
      )

      git!(["tag", "leger"], src)
      git!(["checkout", "-q", "-b", "dev"], src)
      commit!(src, "moi@example.com", "c4 dev")
      git!(["clone", "-q", "--bare", src, remote])

      %{root: root, remote: remote}
    end

    test "remplace l'email partout, garde les autres, pousse branches et tags", ctx do
      steps = self()

      assert {:ok, :rewritten} =
               Rewriter.run("moi/projet", ["moi@example.com"], @noreply,
                 backup_root: Path.join(ctx.root, "backups"),
                 remote_url: ctx.remote,
                 notify: &send(steps, {:step, &1})
               )

      assert_received {:step, :backup}
      assert_received {:step, :rewrite}
      assert_received {:step, :push}

      log = git!(["log", "--all", "--format=%ae|%ce|%s"], ctx.remote)

      assert log =~ "#{@noreply}|#{@noreply}|c1 moi"
      assert log =~ "autre@ex.org|autre@ex.org|c2 autre"
      assert log =~ "#{@noreply}|ci@ex.org|c3 moi par la CI"
      assert log =~ "#{@noreply}|#{@noreply}|c4 dev"
      refute String.downcase(log) =~ "moi@example.com"

      # Tags réécrits (annoté et léger), fichiers conservés.
      assert git!(["cat-file", "-t", "v1"], ctx.remote) |> String.trim() == "tag"
      assert git!(["cat-file", "tag", "v1"], ctx.remote) =~ "tagger Moi <#{@noreply}>"
      assert git!(["log", "-1", "--format=%ae", "leger"], ctx.remote) =~ @noreply
      assert git!(["show", "main:a.txt"], ctx.remote) == "contenu\n"

      # La sauvegarde garde l'historique d'origine.
      backup = Path.join([ctx.root, "backups", "moi__projet.git"])
      assert git!(["log", "--all", "--format=%ae"], backup) =~ "Moi@Example.com"
    end

    test "ne pousse rien si aucun commit ne contient l'email", ctx do
      before = git!(["rev-parse", "main"], ctx.remote)

      assert {:ok, :unchanged} =
               Rewriter.run("moi/projet", ["absent@nulle.part"], @noreply,
                 backup_root: Path.join(ctx.root, "backups"),
                 remote_url: ctx.remote
               )

      assert git!(["rev-parse", "main"], ctx.remote) == before
    end

    test "signale l'étape en échec", ctx do
      assert {:error, :backup, _out} =
               Rewriter.run("moi/projet", ["moi@example.com"], @noreply,
                 backup_root: Path.join(ctx.root, "backups"),
                 remote_url: Path.join(ctx.root, "inexistant.git")
               )
    end
  end

  defp commit!(dir, author, message, opts \\ []) do
    committer = Keyword.get(opts, :committer, author)

    {_, 0} =
      System.cmd("git", ["commit", "-q", "--allow-empty", "-m", message],
        cd: dir,
        env: [
          {"GIT_AUTHOR_NAME", "Moi"},
          {"GIT_AUTHOR_EMAIL", author},
          {"GIT_COMMITTER_NAME", "Moi"},
          {"GIT_COMMITTER_EMAIL", committer}
        ]
      )
  end

  defp git!(args, dir \\ nil) do
    opts = [stderr_to_stdout: true] ++ if(dir, do: [cd: dir], else: [])
    {out, 0} = System.cmd("git", args, opts)
    out
  end
end
