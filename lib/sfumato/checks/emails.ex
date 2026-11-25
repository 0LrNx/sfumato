defmodule Sfumato.Checks.Emails do
  @moduledoc """
  Détecte les emails personnels exposés dans les métadonnées de commits.

  Sources, de la plus exhaustive à la plus large :

    1. historique git complet (toutes branches, tags et PR) de tous les
       dépôts du compte, de leurs wikis et de ses gists ;
    2. recherche GitHub des commits du compte (`author:` / `committer:`),
       y compris dans les dépôts d'autres personnes ;
    3. dépôts externes où le compte a poussé récemment (events), sur la
       branche poussée ;
    4. recherche GitHub par email, pour chaque adresse rattachée au compte
       (dont celles déjà corrigées par sfumato).

  L'historique d'un dépôt contient aussi les commits des autres
  contributeurs : seuls les emails rattachés au compte sont signalés (voir
  `known_emails/4`).
  """

  @behaviour Sfumato.Check

  alias Sfumato.{Backups, Finding, Git}
  alias Sfumato.GitHub.{Client, Repo}

  @git_concurrency 4
  @clone_timeout :timer.minutes(5)
  @max_external_repos 30

  @impl true
  def name, do: :emails

  @impl true
  def run(user) do
    with {:ok, profile} <- Client.get("/users/#{user}") do
      login = profile["login"]
      cov = %{notes: [], problems: []}

      {api, linked, cov} = api_sources(login, cov)
      {git, cloned, cov} = git_sources(login, cov)

      manifests = Backups.resolved_manifests(login, [login, profile["name"]])
      known = known_emails(linked, git, profile, manifests)
      {searched, cov} = email_search(known, cov)

      # Les dépôts clonés font foi : l'index de recherche garde les anciens
      # SHA d'un historique réécrit (signalés par le check StaleCommits).
      {remote, dropped} = drop_cloned(api ++ searched, cloned)

      cov =
        if dropped > 0,
          do:
            note(
              cov,
              "#{dropped} résultat(s) de recherche ignoré(s) dans des dépôts clonés " <>
                "(l'historique git fait foi ; anciens commits réécrits : check dédié)"
            ),
          else: cov

      findings =
        (git ++ remote)
        |> extract_occurrences(known)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(&to_finding(&1, login))

      {:ok, findings, %{notes: Enum.reverse(cov.notes), problems: Enum.reverse(cov.problems)}}
    end
  end

  # -- extraction (pure, testée) ----------------------------------------------

  @doc """
  Transforme des commits normalisés (`from_api/2`, `from_git/2`) en couples
  `{email, occurrence}`, pour les seuls emails de `known`. Un email auteur et
  committer d'un même commit donne une occurrence avec les deux rôles ; un
  même commit vu par plusieurs sources n'est gardé qu'une fois (la première,
  donc l'historique git s'il est passé en premier).
  """
  @spec extract_occurrences([map()], MapSet.t()) :: [{String.t(), Finding.occurrence()}]
  def extract_occurrences(records, known) do
    records
    |> Enum.flat_map(fn r ->
      [author: normalize(r.author_email), committer: normalize(r.committer_email)]
      |> Enum.reject(fn {_role, email} -> is_nil(email) or not MapSet.member?(known, email) end)
      |> Enum.group_by(fn {_role, email} -> email end, fn {role, _email} -> role end)
      |> Enum.map(fn {email, roles} -> {email, occurrence(r, roles)} end)
    end)
    |> Enum.uniq_by(fn {email, occ} -> {email, occ.repo, occ.sha} end)
  end

  @doc """
  Écarte les commits venus de l'API (recherche, events) dont le dépôt a été
  cloné : son historique git est complet et à jour, alors que l'index de
  recherche de GitHub garde les anciens SHA d'un historique réécrit, qui
  apparaîtraient comme encore à corriger. `cloned` contient les identifiants
  de dépôts en minuscules. Renvoie `{gardés, nombre écartés}`.
  """
  @spec drop_cloned([map()], MapSet.t()) :: {[map()], non_neg_integer()}
  def drop_cloned(records, cloned) do
    {dropped, kept} =
      Enum.split_with(records, &MapSet.member?(cloned, String.downcase(&1.repo || "")))

    {kept, length(dropped)}
  end

  @doc """
  Emails rattachés au compte :
    * `linked` : vus par GitHub comme ceux du compte (recherche, API) ;
    * ceux des corrections précédentes (manifestes de sauvegarde) ;
    * l'email public du profil ;
    * dans ses propres dépôts, ceux dont le nom d'auteur ou de committer
      est le login ou le nom du profil.
  """
  @spec known_emails([String.t()], [map()], map(), [map()]) :: MapSet.t()
  def known_emails(linked, git_records, profile, manifests) do
    names =
      [profile["login"], profile["name"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    by_name =
      for r <- git_records,
          {name, email} <- [
            {r.author_name, r.author_email},
            {r.committer_name, r.committer_email}
          ],
          MapSet.member?(names, String.downcase(String.trim(name || ""))),
          do: email

    from_manifests = Enum.flat_map(manifests, &(&1["emails"] || []))

    (linked ++ by_name ++ from_manifests ++ [profile["email"]])
    |> Enum.map(&normalize/1)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  @doc "Normalise un commit de l'API (commits ou recherche)."
  @spec from_api(map(), String.t()) :: map()
  def from_api(item, repo) do
    %{
      repo: repo,
      sha: item["sha"] || "",
      url: item["html_url"],
      date: get_in(item, ["commit", "author", "date"]),
      message: item |> get_in(["commit", "message"]) |> first_line(),
      author_name: get_in(item, ["commit", "author", "name"]),
      author_email: get_in(item, ["commit", "author", "email"]),
      committer_name: get_in(item, ["commit", "committer", "name"]),
      committer_email: get_in(item, ["commit", "committer", "email"]),
      location: :history
    }
  end

  @doc "Normalise un commit lu par `Sfumato.Git`."
  @spec from_git(Git.commit(), String.t()) :: map()
  def from_git(commit, repo),
    do: Map.merge(commit, %{repo: repo, url: Repo.commit_url(repo, commit.sha)})

  @doc """
  Vrai pour une adresse noreply de GitHub (`…@users.noreply.github.com`, ou
  `noreply@github.com`, committer des commits faits via l'interface web).
  Ces adresses ne sont jamais des fuites.
  """
  @spec noreply?(String.t()) :: boolean()
  def noreply?(email),
    do: email == "noreply@github.com" or String.ends_with?(email, "noreply.github.com")

  # -- sources API ------------------------------------------------------------

  defp api_sources(login, cov) do
    {author, cov} = search(cov, "author:#{login}", 10)
    {committer, cov} = search(cov, "committer:#{login}", 10)
    {external, cov} = pushed_external(login, cov)

    # Seul le rôle cherché appartient au compte : le committer d'un commit
    # trouvé par author: peut être un mainteneur, et inversement.
    linked =
      Enum.map(author ++ external, & &1.author_email) ++ Enum.map(committer, & &1.committer_email)

    {author ++ committer ++ external, linked, cov}
  end

  defp search(cov, query, max_pages) do
    case Client.get_all("/search/commits", [q: query], items: "items", max_pages: max_pages) do
      {:ok, items, complete?} ->
        records = Enum.map(items, &from_api(&1, get_in(&1, ["repository", "full_name"]) || "?"))

        cov =
          note(cov, "Recherche GitHub « #{query} » : #{length(records)} commit(s)")

        cov =
          if complete?,
            do: cov,
            else:
              problem(cov, "recherche « #{query} » tronquée (GitHub plafonne à 1000 résultats)")

        {records, cov}

      {:error, reason} ->
        {[], problem(cov, "recherche « #{query} » : #{format(reason)}")}
    end
  end

  # Dépôts d'autres personnes où le compte a poussé récemment, sur la
  # branche poussée (la recherche ne couvre que les branches par défaut).
  defp pushed_external(login, cov) do
    case Client.get_all("/users/#{login}/events/public", [], max_pages: 3) do
      {:ok, events, _complete?} ->
        targets =
          for %{"type" => "PushEvent", "repo" => %{"name" => repo}, "payload" => payload} <-
                events,
              not same?(Repo.owner(repo), login),
              uniq: true,
              do: {repo, Map.get(payload, "ref")}

        {records, cov} =
          targets
          |> Enum.take(@max_external_repos)
          |> Enum.reduce({[], cov}, fn {repo, ref}, {acc, cov} ->
            params = [author: login] ++ if(ref, do: [sha: ref], else: [])

            case Client.get_all("/repos/#{repo}/commits", params, max_pages: 3) do
              {:ok, items, _} -> {acc ++ Enum.map(items, &from_api(&1, repo)), cov}
              {:error, :not_found} -> {acc, cov}
              {:error, reason} -> {acc, problem(cov, "#{repo} : #{format(reason)}")}
            end
          end)

        {records, note(cov, "Dépôts externes poussés récemment : #{length(targets)}")}

      {:error, reason} ->
        {[], problem(cov, "activité récente (events) : #{format(reason)}")}
    end
  end

  defp email_search(known, cov) do
    {records, cov} =
      known
      |> Enum.sort()
      |> Enum.reduce({[], cov}, fn email, {acc, cov} ->
        {a, cov} = search_quiet(cov, "author-email:#{email}")
        {c, cov} = search_quiet(cov, "committer-email:#{email}")
        {acc ++ a ++ c, cov}
      end)

    {records, note(cov, "Recherche par email sur tout GitHub : #{MapSet.size(known)} adresse(s)")}
  end

  # Comme search/3, sans une ligne de couverture par requête.
  defp search_quiet(cov, query) do
    case Client.get_all("/search/commits", [q: query], items: "items", max_pages: 3) do
      {:ok, items, _} ->
        {Enum.map(items, &from_api(&1, get_in(&1, ["repository", "full_name"]) || "?")), cov}

      {:error, reason} ->
        {[], problem(cov, "recherche « #{query} » : #{format(reason)}")}
    end
  end

  # -- source git -------------------------------------------------------------

  defp git_sources(login, cov) do
    me? = same?(Client.authenticated_login(), login)

    {repos_path, repos_params, gists_path} =
      if me?,
        do: {"/user/repos", [affiliation: "owner,organization_member"], "/gists"},
        else: {"/users/#{login}/repos", [type: "owner"], "/users/#{login}/gists"}

    cov =
      if me?,
        do: note(cov, "Compte authentifié : dépôts privés et gists secrets inclus"),
        else: note(cov, "Dépôts publics seulement (pas de jeton pour ce compte)")

    {repos, cov} = list(cov, repos_path, repos_params, "liste des dépôts")

    # Dépôts d'organisation : seulement ceux où l'utilisateur est admin, donc
    # qu'il peut corriger ou recréer (cloner toute une orga serait long).
    {own, org} = Enum.split_with(repos, &same?(get_in(&1, ["owner", "login"]), login))
    org = Enum.filter(org, &get_in(&1, ["permissions", "admin"]))
    repos = own ++ org
    managed = MapSet.new(org, &String.downcase(&1["owner"]["login"]))

    cov =
      if org == [],
        do: cov,
        else:
          note(
            cov,
            "#{length(org)} dépôt(s) d'organisation où tu es admin inclus " <>
              "(#{managed |> Enum.sort() |> Enum.join(", ")})"
          )

    {gists, cov} = list(cov, gists_path, [], "liste des gists")

    # Dépôts privés (et leurs wikis) et gists secrets : visibles seulement
    # du propriétaire et des collaborateurs.
    private =
      MapSet.new(
        Enum.flat_map(repos, fn r ->
          if r["private"], do: [r["full_name"], r["full_name"] <> ".wiki"], else: []
        end) ++
          for(g <- gists, g["public"] == false, do: "gist:#{login}/#{g["id"]}")
      )

    targets =
      Enum.flat_map(repos, fn r ->
        wiki = if r["has_wiki"], do: [r["full_name"] <> ".wiki"], else: []
        [r["full_name"] | wiki]
      end) ++ Enum.map(gists, &"gist:#{login}/#{&1["id"]}")

    env = Client.git_auth_env()

    results =
      targets
      |> Task.async_stream(&Git.history(Repo.remote_url(&1), env),
        max_concurrency: @git_concurrency,
        timeout: @clone_timeout,
        on_timeout: :kill_task
      )
      |> Enum.zip(targets)

    {records, cov, scanned, cloned} =
      Enum.reduce(results, {[], cov, %{repo: 0, wiki: 0, gist: 0}, MapSet.new()}, fn
        {{:ok, {:ok, commits}}, id}, {acc, cov, n, cloned} ->
          {acc ++
             Enum.map(
               commits,
               &(from_git(&1, id) |> Map.put(:private, id in private) |> Map.put(:managed, true))
             ), cov, Map.update!(n, Repo.kind(id), &(&1 + 1)),
           MapSet.put(cloned, String.downcase(id))}

        {{:ok, {:error, out}}, id}, {acc, cov, n, cloned} ->
          # Un wiki activé mais jamais créé n'existe pas côté git.
          if Repo.kind(id) == :wiki and out =~ ~r/not found/i,
            do: {acc, cov, n, cloned},
            else: {acc, problem(cov, "#{id} : clone impossible (#{last_line(out)})"), n, cloned}

        {{:exit, _}, id}, {acc, cov, n, cloned} ->
          {acc, problem(cov, "#{id} : clone trop long, abandonné"), n, cloned}
      end)

    cov =
      note(
        cov,
        "Historique git complet (toutes branches, tags et PR) : " <>
          "#{scanned.repo} dépôt(s), #{scanned.wiki} wiki(s), #{scanned.gist} gist(s), " <>
          "#{length(records)} commit(s)"
      )

    {records, cloned, cov}
  end

  defp list(cov, path, params, label) do
    case Client.get_all(path, params, max_pages: 20) do
      {:ok, items, true} -> {items, cov}
      {:ok, items, false} -> {items, problem(cov, "#{label} tronquée à #{length(items)}")}
      {:error, reason} -> {[], problem(cov, "#{label} : #{format(reason)}")}
    end
  end

  # -- finding ----------------------------------------------------------------

  defp to_finding({email, occurrences}, login) do
    # Plus récents d'abord (dates ISO 8601 : l'ordre lexical suffit).
    occurrences = Enum.sort_by(occurrences, &(&1.date || ""), :desc)
    repo_count = occurrences |> Enum.map(& &1.repo) |> Enum.uniq() |> length()

    # Les tiens : dépôts à toi, ou d'orga où tu es admin (clonés).
    {mine, others} =
      Enum.split_with(occurrences, &(&1.managed or same?(Repo.owner(&1.repo), login)))

    {fixable, pr_only} = Enum.split_with(mine, &(&1.location == :history))

    breakdown =
      [
        {length(fixable),
         "dans tes dépôts (ou d'orga où tu es admin), wikis et gists (corrigeables : touche c)"},
        {length(pr_only),
         "seulement dans des PR de ces dépôts (purgeables en recréant le dépôt : touche r)"},
        {length(others), "dans des dépôts d'autres personnes (à demander aux mainteneurs)"}
      ]
      |> Enum.reject(&(elem(&1, 0) == 0))
      |> Enum.map_join("\n", fn {n, label} -> "  - #{n} #{label}" end)

    private = Enum.count(occurrences, &Map.get(&1, :private, false))
    all_private? = private == length(occurrences)

    # Un dépôt privé n'est lisible que par ses collaborateurs : fuite moins
    # grave, mais elle deviendrait publique si le dépôt l'était un jour.
    breakdown =
      cond do
        private == 0 ->
          breakdown

        all_private? ->
          breakdown <>
            "\n  Tous dans des dépôts privés : moins grave, seuls tes collaborateurs " <>
            "les voient (à corriger avant de rendre un dépôt public)."

        true ->
          breakdown <>
            "\n  Dont #{private} dans des dépôts privés (moins grave : visibles " <>
            "seulement de tes collaborateurs)."
      end

    %Finding{
      check: :emails,
      severity: if(all_private?, do: :medium, else: :high),
      title: "Email exposé : #{email}",
      subject: email,
      detail:
        "Présent dans #{length(occurrences)} commit(s) sur #{repo_count} dépôt(s) " <>
          "(auteur ou committer) :\n#{breakdown}",
      fix:
        "Activer « Keep my email addresses private » et « Block command line pushes " <>
          "that expose my email » dans Settings > Emails, puis corriger l'historique " <>
          "de tes dépôts (touche c).",
      occurrences: occurrences
    }
  end

  # -- utilitaires ------------------------------------------------------------

  defp occurrence(r, roles) do
    %{
      repo: r.repo,
      sha: r.sha,
      url: r.url,
      date: r.date,
      message: first_line(r.message),
      roles: roles,
      location: r.location,
      private: Map.get(r, :private, false),
      managed: Map.get(r, :managed, false)
    }
  end

  defp normalize(email) when is_binary(email) and email != "" do
    email = email |> String.trim() |> String.downcase()
    if email == "" or noreply?(email), do: nil, else: email
  end

  defp normalize(_), do: nil

  defp first_line(nil), do: ""
  defp first_line(message), do: message |> String.split("\n", parts: 2) |> hd() |> String.trim()

  defp last_line(out), do: out |> String.split("\n", trim: true) |> List.last("")

  defp same?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same?(_, _), do: false

  defp note(cov, text), do: %{cov | notes: [text | cov.notes]}
  defp problem(cov, text), do: %{cov | problems: [text | cov.problems]}

  defp format(reason), do: Client.describe_error(reason)
end
