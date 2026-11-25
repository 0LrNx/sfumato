<p align="center">
  <b>English</b> · <a href="README.fr.md">Français</a>
</p>

<p align="center">
  <img src="assets/banner.svg" alt="sfumato: erase your footprint on GitHub" width="100%">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Elixir-1.20-4B275F?logo=elixir&logoColor=white" alt="Elixir 1.20">
  <img src="https://img.shields.io/badge/interface-terminal-2d2119" alt="Terminal interface">
  <img src="https://img.shields.io/badge/GitHub-REST%20%26%20GraphQL-181717?logo=github" alt="GitHub API">
</p>

<p align="center">
  <b>Audit and clean up your GitHub footprint, from the terminal.</b><br>
  Finds the personal email addresses left in your commits, then makes them disappear,<br>
  history, pull requests and old commits included.
</p>

---

## Why

Every commit carries its author's email address. One forgotten `git config user.email`
on a laptop, and your personal or work address ends up, in plain text, in the history
of your public repositories. Anyone can read it, and bots harvest it for spam and
phishing.

Turning on "Keep my email addresses private" only protects your **future** commits.
The old ones stay. Rewriting history isn't enough either: GitHub keeps serving the old
commits in pull requests and by their SHA.

**sfumato** goes all the way: it finds every occurrence, then fixes what can be fixed,
repository by repository, with a backup before every change.

> *Sfumato*, from the Italian *fumo* ("smoke"): Leonardo da Vinci's technique where
> outlines soften until they vanish. That's what we do here with your traces.

## What sfumato finds

| Source | What is checked |
| --- | --- |
| **Full git history** | Every branch, tag and PR ref of your repositories, their wikis, your gists, and the organization repositories where you are an admin. |
| **GitHub search** | Your commits anywhere on GitHub (`author:`, `committer:`), including other people's repositories, plus a search for each email address linked to your account. |
| **Recent activity** | External repositories you recently pushed to. |
| **Account** | Your profile's public email and the emails in your public GPG keys. |
| **Old commits** | After a fix, the old SHAs that GitHub still serves. |

Each leak is ranked by severity. An address that only appears in private repositories is
flagged as **less severe**: only your collaborators can see it, as long as the repository
stays private.

## What sfumato fixes

<table>
<tr>
<td width="50%" valign="top">

### `c` Rewrite

For repositories you can push to:

1. full backup (`clone --mirror`);
2. affected commits rewritten to your GitHub `noreply` address;
3. force-push of branches and tags.

Fast, but pull requests and old SHAs keep the old address.

</td>
<td width="50%" valign="top">

### `r` Recreate

To **really** erase the traces:

1. full backup (repository, PRs, wiki);
2. the old repository is renamed, a new one receives the cleaned history;
3. issues, PRs, releases, labels, milestones, collaborators, teams and wiki are migrated;
4. the old repository is deleted, then sfumato checks that the old SHAs are gone.

</td>
</tr>
</table>

The `m` key also writes a **mailmap** for `git filter-repo`, if you'd rather do it all
yourself.

## Safeguards

Rewriting or deleting a repository is a big deal. sfumato is built so that nothing gets
lost.

- **Backup first**, in `sfumato-backups/`, with a manifest used later to check that the
  old commits are really gone.
- **Explicit confirmation**: you have to type your username to start a fix.
- **Automatic rollback**: if the new repository can't be pushed, it is deleted and the
  old one gets its name back.
- **Nothing is deleted if the migration is incomplete**: the old repository is made
  private and the report lists what's left to do.
- **Refuses when it wouldn't help**: a fork, or a public repository with forks, would
  keep the old commits. sfumato says so instead of pretending.
- **Nobody gets pinged by mistake**: the confirmation screen shows who will receive
  notifications (collaborators, watchers, open issues), and `@mentions` copied into
  archived PRs and releases are neutralized.
- **Report** in Markdown for every recreated repository: migration counts, problems,
  settings to redo by hand (webhooks, secrets, branch protection, Pages).

## Getting started

Requirements: [Elixir](https://elixir-lang.org/install.html) 1.20 and `git`. The
[GitHub CLI](https://cli.github.com/) (`gh`) is recommended for signing in.

```sh
git clone https://github.com/0LrNx/sfumato.git
cd sfumato
mix deps.get
mix sfumato
```

Type your GitHub username, then press Enter.

> The interface is in French for now. The keys below work the same either way.

**Signing in.** Without a token, the API is limited to 60 requests per hour and only
public repositories are visible. Press `Tab` on the home screen to sign in with `gh`, or
set `GITHUB_TOKEN`. Recreating also needs the `delete_repo` scope, which sfumato offers
to add (`Tab` on the confirmation screen):

```sh
gh auth refresh --hostname github.com --scopes delete_repo
```

## Keys

| Screen | Keys |
| --- | --- |
| Home | `Enter` scan · `Tab` sign in to GitHub · `Esc` quit |
| Results | `↑` `↓` move · `Enter` show repositories, then commits · `o` open a commit in the browser · `v` scan coverage |
| Anywhere in the results | `s` rescan · `c` rewrite · `r` recreate · `m` mailmap · `Esc` back · `q` quit |
| Choosing repositories | `Space` toggle · `a` toggle all · `Enter` continue |
| Confirmation | `↑` `↓` scroll · type your username, then `Enter` |

## How it works

```mermaid
flowchart LR
    A[Scan] --> B[Git history<br>branches, tags, PRs]
    A --> C[GitHub search<br>commits, emails]
    A --> D[Account<br>profile, GPG keys]
    A --> E[Backups<br>old SHAs]
    B & C & D & E --> F{Leaks<br>by severity}
    F -->|c| G[Rewrite<br>+ force-push]
    F -->|r| H[Recreate<br>+ migrate]
    F -->|m| I[Mailmap]
    G & H --> J[(sfumato-backups/)]
```

Backups also feed the next scan: sfumato reads the old commits from them and asks GitHub
whether it still serves them.

## Limits

- A repository owned by someone else can only be recreated by its owner. sfumato lists
  those repositories, with the reason, under "Non proposés" (not offered).
- Stars and watchers can't be transferred when recreating.
- Public forks of a repository keep its old commits. In that case, use GitHub Support's
  "Remove sensitive data" form, with the SHAs listed by sfumato.
- Copies already made (clones, archives, third-party caches) are out of any tool's reach.

## Personal data

The mailmap (`mailmap-*.txt`) and the backups (`sfumato-backups/`) contain your email
addresses. They are ignored by git; don't share them.

## Tests

```sh
mix test
```

The tests use real local git repositories and a fake GitHub API: no network calls, no
real repository touched.

<p align="center">
  <img src="assets/logo.svg" alt="" width="72"><br>
  <sub><i>What fades away can no longer be seen.</i></sub>
</p>
