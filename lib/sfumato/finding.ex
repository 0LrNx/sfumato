defmodule Sfumato.Finding do
  @moduledoc """
  Une fuite d'information détectée par un check.

  `occurrences` liste, quand le check les connaît, les endroits précis où la
  fuite apparaît (ex. : les commits qui exposent un email). Le TUI s'en sert
  pour la navigation dépôts -> commits.
  """

  @enforce_keys [:check, :severity, :title]
  defstruct [:check, :severity, :title, subject: nil, detail: "", fix: "", occurrences: []]

  @type severity :: :low | :medium | :high
  @type role :: :author | :committer

  # :history      atteignable depuis une branche ou un tag (corrigeable) ;
  # :pull_request n'existe plus que dans une PR (lecture seule) ;
  # :stale        ancien commit réécrit, encore servi par GitHub.
  @type location :: :history | :pull_request | :stale

  @type occurrence :: %{
          repo: String.t(),
          sha: String.t(),
          url: String.t() | nil,
          date: String.t() | nil,
          message: String.t(),
          roles: [role()],
          location: location(),
          # Dépôt privé ou gist secret : exposition limitée aux collaborateurs.
          private: boolean(),
          # Dépôt cloné par le scan : à l'utilisateur ou à une orga où il est admin.
          managed: boolean()
        }

  @type t :: %__MODULE__{
          check: atom(),
          severity: severity(),
          title: String.t(),
          # La donnée exposée elle-même (ex. : l'email), si le check la connaît.
          subject: String.t() | nil,
          detail: String.t(),
          fix: String.t(),
          occurrences: [occurrence()]
        }
end
