defmodule Sfumato.Checks.Account do
  @moduledoc """
  Emails exposés par le compte lui-même, hors commits :

    * l'email public du profil ;
    * les emails des clés GPG publiques (servies en clair sur
      `https://github.com/<login>.gpg`).
  """

  @behaviour Sfumato.Check

  alias Sfumato.Checks.Emails
  alias Sfumato.Finding
  alias Sfumato.GitHub.Client

  @impl true
  def name, do: :account

  @impl true
  def run(user) do
    with {:ok, profile} <- Client.get("/users/#{user}") do
      login = profile["login"]
      profile_findings = profile_email(profile)

      case Client.get_all("/users/#{login}/gpg_keys") do
        {:ok, keys, _} ->
          notes = [
            "Profil : email public #{if profile_findings == [], do: "masqué", else: "affiché"}",
            "Clés GPG publiques : #{length(keys)} clé(s)"
          ]

          {:ok, profile_findings ++ gpg_findings(keys, login), %{notes: notes, problems: []}}

        {:error, reason} ->
          {:ok, profile_findings, %{notes: [], problems: ["clés GPG : #{inspect(reason)}"]}}
      end
    end
  end

  @doc "Emails (hors noreply) présents dans des clés GPG de l'API."
  @spec gpg_emails([map()]) :: [String.t()]
  def gpg_emails(keys) do
    keys
    |> Enum.flat_map(fn key ->
      Enum.flat_map([key | key["subkeys"] || []], &(&1["emails"] || []))
    end)
    |> Enum.map(&(&1["email"] |> to_string() |> String.downcase()))
    |> Enum.reject(&(&1 == "" or Emails.noreply?(&1)))
    |> Enum.uniq()
  end

  defp profile_email(%{"email" => email}) when is_binary(email) and email != "" do
    [
      %Finding{
        check: :account,
        severity: :high,
        title: "Email public sur le profil : #{email}",
        subject: String.downcase(email),
        detail: "Affiché sur ta page de profil et renvoyé par l'API (/users/<login>).",
        fix: "Settings > Profile > Public email : choisir « Don't show my email address »."
      }
    ]
  end

  defp profile_email(_), do: []

  defp gpg_findings(keys, login) do
    for email <- gpg_emails(keys) do
      %Finding{
        check: :account,
        severity: :medium,
        title: "Email dans une clé GPG publique : #{email}",
        subject: email,
        detail:
          "Toute clé GPG ajoutée au compte est publiée en clair sur https://github.com/#{login}.gpg.",
        fix:
          "Remplacer la clé par une clé dont l'identité utilise l'adresse noreply " <>
            "(Settings > SSH and GPG keys). Si la clé a été envoyée sur des serveurs " <>
            "de clés, elle y reste."
      }
    end
  end
end
