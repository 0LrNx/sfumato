defmodule Sfumato.GitFixture do
  @moduledoc false
  # Dépôts git jetables pour les tests.

  def tmp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  def commit!(dir, author, message, opts \\ []) do
    committer = Keyword.get(opts, :committer, author)
    name = Keyword.get(opts, :name, "Moi")

    {_, 0} =
      System.cmd("git", ["commit", "-q", "--allow-empty", "-m", message],
        cd: dir,
        env: [
          {"GIT_AUTHOR_NAME", name},
          {"GIT_AUTHOR_EMAIL", author},
          {"GIT_COMMITTER_NAME", name},
          {"GIT_COMMITTER_EMAIL", committer}
        ]
      )

    dir |> git!(["rev-parse", "HEAD"]) |> String.trim()
  end

  def git!(dir \\ nil, args) do
    opts = [stderr_to_stdout: true] ++ if(dir, do: [cd: dir], else: [])
    {out, 0} = System.cmd("git", args, opts)
    out
  end
end
