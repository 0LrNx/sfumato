defmodule Mix.Tasks.Sfumato do
  @shortdoc "Lance le TUI sfumato"
  @moduledoc "Lance le TUI : `mix sfumato`. Utilise `GITHUB_TOKEN` s'il est défini."

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    Sfumato.run()
  end
end
