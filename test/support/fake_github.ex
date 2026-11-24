defmodule Sfumato.FakeGitHub do
  @moduledoc false
  # Fausse API GitHub pour les tests : chaque appel est journalisé puis
  # confié au gestionnaire du test, `fn method, path, body -> réponse end`.
  # État dans le dictionnaire du processus : le code testé doit tourner
  # dans le processus du test.

  def setup(handler) do
    Process.put(:fake_github_handler, handler)
    Process.put(:fake_github_calls, [])
  end

  def calls, do: Enum.reverse(Process.get(:fake_github_calls, []))

  def get(path, _params \\ []), do: call(:get, path, nil)

  def get_all(path, params \\ [], _opts \\ []) do
    case call(:get_all, path, params) do
      {:ok, items} -> {:ok, items, true}
      other -> other
    end
  end

  def post(path, body), do: call(:post, path, body)
  def patch(path, body), do: call(:patch, path, body)
  def put(path, body), do: call(:put, path, body)
  def delete(path), do: call(:delete, path, nil)
  def graphql(_query, variables), do: call(:graphql, "/graphql", variables)
  def download_asset(repo, id), do: call(:download, "/repos/#{repo}/releases/assets/#{id}", nil)

  def upload_asset(url, name, content, _type),
    do: call(:upload, url, %{name: name, content: content})

  defp call(method, path, body) do
    Process.put(:fake_github_calls, [{method, path, body} | Process.get(:fake_github_calls, [])])
    Process.get(:fake_github_handler).(method, path, body)
  end
end
