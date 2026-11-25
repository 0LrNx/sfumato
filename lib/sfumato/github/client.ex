defmodule Sfumato.GitHub.Client do
  @moduledoc """
  Client minimal pour l'API REST GitHub.

  Jeton : `GITHUB_TOKEN`, sinon celui de la CLI `gh` si elle est connectée
  (`gh auth token`). Sans jeton, l'API limite à 60 requêtes/heure : un scan
  complet n'y tient pas.
  """

  @doc """
  Lecture. Renvoie le corps décodé ; `{:error, :not_found}` sur 404, `{:ok, []}`
  pour un dépôt vide (409). Sur une limite de débit courte, attend et
  réessaie ; sinon `{:error, {:rate_limited, reset}}`.
  """
  @spec get(String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def get(path, params \\ []) do
    with {:ok, %Req.Response{body: body}} <- request(path, params), do: {:ok, body}
  end

  @doc """
  Écriture (corps JSON). Tout code 2xx est un succès. Une erreur de l'API
  renvoie `{:error, {:http, status, message}}` : le message de GitHub donne
  souvent la cause (nom déjà pris, droit manquant…).
  """
  @spec post(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def post(path, body), do: write(:post, path, json: body)

  @doc "Comme `post/2`."
  @spec patch(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def patch(path, body), do: write(:patch, path, json: body)

  @doc "Comme `post/2`."
  @spec put(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def put(path, body), do: write(:put, path, json: body)

  @doc "Comme `post/2`, sans corps."
  @spec delete(String.t()) :: {:ok, term()} | {:error, term()}
  def delete(path), do: write(:delete, path, [])

  @doc "Requête GraphQL. Les erreurs GraphQL deviennent `{:error, message}`."
  @spec graphql(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def graphql(query, variables) do
    case post("/graphql", %{query: query, variables: variables}) do
      {:ok, %{"errors" => [%{"message" => message} | _]}} -> {:error, message}
      {:ok, %{"data" => data}} -> {:ok, data}
      {:ok, other} -> {:error, "réponse GraphQL inattendue : #{inspect(other)}"}
      error -> error
    end
  end

  @doc "Contenu binaire d'un asset de release (suit la redirection vers le stockage)."
  @spec download_asset(String.t(), integer()) :: {:ok, binary()} | {:error, term()}
  def download_asset(repo, asset_id) do
    write(:get, "/repos/#{repo}/releases/assets/#{asset_id}",
      headers: [accept: "application/octet-stream"],
      decode_body: false
    )
  end

  @doc "Envoie un asset sur une release (`upload_url` tel que renvoyé par l'API)."
  @spec upload_asset(String.t(), String.t(), binary(), String.t()) ::
          {:ok, term()} | {:error, term()}
  def upload_asset(upload_url, name, content, content_type) do
    url = String.replace(upload_url, ~r/\{.*\}$/, "")

    write(:post, url,
      params: [name: name],
      body: content,
      headers: [content_type: content_type || "application/octet-stream"]
    )
  end

  @doc """
  Scopes du jeton : liste pour un jeton OAuth classique (celui de `gh`),
  `:unknown` pour un jeton fine-grained (ses droits ne sont pas annoncés).
  """
  @spec scopes() :: {:ok, [String.t()] | :unknown} | {:error, term()}
  def scopes do
    with {:ok, resp} <- request("/user", []) do
      case Req.Response.get_header(resp, "x-oauth-scopes") do
        [value | _] -> {:ok, value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)}
        [] -> {:ok, :unknown}
      end
    end
  end

  @doc """
  Suit la pagination (en-tête `link`) et concatène les pages.

  Options : `:items` (clé de la liste dans la réponse, ex. `"items"` pour la
  recherche), `:max_pages` (défaut 10). Renvoie `{:ok, items, complete?}` :
  `complete?` est faux si `max_pages` a coupé la liste.
  """
  @spec get_all(String.t(), keyword(), keyword()) ::
          {:ok, [term()], boolean()} | {:error, term()}
  def get_all(path, params \\ [], opts \\ []) do
    params = Keyword.put_new(params, :per_page, 100)
    collect(path, params, Keyword.get(opts, :items), Keyword.get(opts, :max_pages, 10), [])
  end

  @doc "Login du compte authentifié par le jeton, ou nil."
  @spec authenticated_login() :: String.t() | nil
  def authenticated_login do
    cached(:sfumato_login, fn ->
      if token() do
        case get("/user") do
          {:ok, %{"login" => login}} -> login
          _ -> nil
        end
      end
    end)
  end

  @doc "Vrai si un jeton est disponible."
  @spec authenticated?() :: boolean()
  def authenticated?, do: token() != nil

  @doc "Origine du jeton : `:env` (GITHUB_TOKEN), `:gh` (CLI GitHub) ou nil."
  @spec token_source() :: :env | :gh | nil
  def token_source do
    cond do
      System.get_env("GITHUB_TOKEN") not in [nil, ""] -> :env
      token() -> :gh
      true -> nil
    end
  end

  @doc "Oublie le jeton et le login en cache (ex. : après `gh auth login`)."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(:sfumato_gh_token)
    :persistent_term.erase(:sfumato_login)
    :ok
  end

  @doc """
  Environnement git qui authentifie les clones HTTPS GitHub avec le jeton
  (dépôts privés, gists secrets), par variables d'environnement plutôt que
  dans la ligne de commande. Vide sans jeton.
  """
  @spec git_auth_env() :: [{String.t(), String.t()}]
  def git_auth_env do
    case token() do
      nil ->
        []

      token ->
        header = "AUTHORIZATION: basic " <> Base.encode64("x-access-token:" <> token)

        [
          {"GIT_CONFIG_COUNT", "2"},
          {"GIT_CONFIG_KEY_0", "http.https://github.com/.extraheader"},
          {"GIT_CONFIG_VALUE_0", header},
          {"GIT_CONFIG_KEY_1", "http.https://gist.github.com/.extraheader"},
          {"GIT_CONFIG_VALUE_1", header}
        ]
    end
  end

  @doc "Message lisible pour une erreur du client."
  @spec describe_error(term()) :: String.t()
  def describe_error({:rate_limited, %DateTime{} = reset}),
    do: "limite de l'API GitHub atteinte, réessaie après #{local_time(reset)}"

  def describe_error(:not_found), do: "introuvable"
  def describe_error({:http, status}), do: "erreur HTTP #{status}"
  def describe_error({:http, status, ""}), do: "erreur HTTP #{status}"
  def describe_error({:http, status, message}), do: "erreur HTTP #{status} (#{message})"
  def describe_error(reason) when is_binary(reason), do: reason
  def describe_error(reason), do: inspect(reason)

  @doc """
  Analyse une réponse 403/429 de GitHub : `{:wait, ms, reset}` si c'est une
  limite de débit (`reset` : `DateTime` UTC de la remise à zéro), sinon
  `:not_rate_limited` (vrai refus d'accès).

    * `retry-after` : limite secondaire, délai donné en secondes ;
    * `x-ratelimit-remaining: 0` + `x-ratelimit-reset` : limite principale ;
    * message « rate limit » sans en-tête : GitHub conseille d'attendre 1 min.
  """
  @spec rate_limit_wait(map(), term(), integer()) ::
          {:wait, non_neg_integer(), DateTime.t()} | :not_rate_limited
  def rate_limit_wait(headers, body, now) do
    header = fn name -> headers |> Map.get(name, []) |> List.first() |> parse_int() end

    cond do
      seconds = header.("retry-after") ->
        wait(seconds, now)

      header.("x-ratelimit-remaining") == 0 and header.("x-ratelimit-reset") ->
        wait(max(header.("x-ratelimit-reset") - now, 0), now)

      is_map(body) and body["message"] |> to_string() |> String.contains?("rate limit") ->
        wait(60, now)

      true ->
        :not_rate_limited
    end
  end

  # -- internes ---------------------------------------------------------------

  defp collect(_url, _params, _key, 0, acc), do: {:ok, acc, false}

  defp collect(url, params, key, pages_left, acc) do
    throttle(url)

    with {:ok, resp} <- request(url, params) do
      items = if key, do: Map.get(resp.body, key, []), else: resp.body
      acc = acc ++ List.wrap(items)

      case next_link(resp) do
        # L'URL suivante porte déjà tous les paramètres.
        nil -> {:ok, acc, true}
        next -> collect(next, [], key, pages_left - 1, acc)
      end
    end
  end

  # L'API de recherche a sa propre limite : 30 requêtes/min avec jeton,
  # 10 sans. On espace les appels plutôt que d'échouer.
  defp throttle(url) do
    if String.contains?(url, "/search/") do
      Process.sleep(if token(), do: 2_100, else: 6_100)
    end
  end

  defp next_link(resp) do
    resp
    |> Req.Response.get_header("link")
    |> Enum.find_value(fn header ->
      case Regex.run(~r/<([^>]+)>;\s*rel="next"/, header) do
        [_, url] -> url
        nil -> nil
      end
    end)
  end

  # Attente maximale avant de réessayer : couvre la limite de recherche
  # (remise à zéro chaque minute) et les limites secondaires, pas la limite
  # horaire, qui peut demander jusqu'à une heure.
  @max_wait_ms :timer.seconds(90)
  @max_attempts 4

  defp request(url, params, attempt \\ 1) do
    case Req.get(new(), url: url, params: params, retry: false) do
      {:ok, %Req.Response{status: 200} = resp} ->
        {:ok, resp}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      # 409 = dépôt vide : pas une erreur
      {:ok, %Req.Response{status: 409} = resp} ->
        {:ok, %{resp | body: []}}

      {:ok, %Req.Response{status: status} = resp} when status in [403, 429] ->
        case rate_limited(resp, attempt) do
          :retry -> request(url, params, attempt + 1)
          :refused -> {:error, {:http, status}}
          error -> error
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Écritures et téléchargements : tout code 2xx est un succès.
  defp write(method, url, opts, attempt \\ 1) do
    case Req.request(new(), [method: method, url: url, retry: false] ++ opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status} = resp} when status in [403, 429] ->
        case rate_limited(resp, attempt) do
          :retry -> write(method, url, opts, attempt + 1)
          :refused -> {:error, {:http, status, api_message(resp.body)}}
          error -> error
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http, status, api_message(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # :retry après attente, :refused si ce n'est pas une limite de débit.
  defp rate_limited(resp, attempt) do
    case rate_limit_wait(resp.headers, resp.body, System.os_time(:second)) do
      :not_rate_limited ->
        :refused

      {:wait, ms, _reset} when ms <= @max_wait_ms and attempt < @max_attempts ->
        Process.sleep(ms)
        :retry

      {:wait, _ms, reset} ->
        {:error, {:rate_limited, reset}}
    end
  end

  defp api_message(%{"message" => message} = body) do
    details =
      body
      |> Map.get("errors", [])
      |> List.wrap()
      |> Enum.map(fn
        %{"message" => m} -> m
        %{"code" => c, "field" => f} -> "#{f} #{c}"
        other -> inspect(other)
      end)

    Enum.join([message | details], " : ")
  end

  defp api_message(body) when is_binary(body) and body != "", do: String.slice(body, 0, 200)
  defp api_message(_), do: ""

  # Une seconde de marge : l'horloge de GitHub et la nôtre diffèrent un peu.
  defp wait(seconds, now),
    do: {:wait, (seconds + 1) * 1000, DateTime.from_unix!(now + seconds)}

  defp parse_int(nil), do: nil

  defp parse_int(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp local_time(utc) do
    {_date, {h, m, _s}} =
      utc
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    :io_lib.format("~2..0B:~2..0B", [h, m]) |> to_string()
  end

  defp new do
    req =
      Req.new(
        base_url: "https://api.github.com",
        headers: [accept: "application/vnd.github+json"]
      )

    case token() do
      nil -> req
      token -> Req.merge(req, auth: {:bearer, token})
    end
  end

  defp token do
    case System.get_env("GITHUB_TOKEN") do
      token when is_binary(token) and token != "" -> token
      _ -> cached(:sfumato_gh_token, &gh_token/0)
    end
  end

  defp gh_token do
    case System.cmd("gh", ["auth", "token"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  rescue
    # gh absent
    _ -> nil
  end

  defp cached(key, fun) do
    case :persistent_term.get(key, :unset) do
      :unset ->
        value = fun.()
        :persistent_term.put(key, value)
        value

      value ->
        value
    end
  end
end
