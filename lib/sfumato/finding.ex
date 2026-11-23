defmodule Sfumato.Finding do
  @moduledoc """
  Une fuite d'information détectée par un check.

  `occurrences` liste, quand le check les connaît, les endroits précis où la
  fuite apparaît (ex. : les commits qui exposent un email). Le TUI s'en sert
  pour la navigation dépôts -> commits.
  """

  @enforce_keys [:check, :severity, :title]
  defstruct [:check, :severity, :title, detail: "", fix: "", occurrences: []]

  @type severity :: :low | :medium | :high
  @type role :: :author | :committer

  @type occurrence :: %{
          repo: String.t(),
          sha: String.t(),
          url: String.t() | nil,
          date: String.t() | nil,
          message: String.t(),
          roles: [role()]
        }

  @type t :: %__MODULE__{
          check: atom(),
          severity: severity(),
          title: String.t(),
          detail: String.t(),
          fix: String.t(),
          occurrences: [occurrence()]
        }
end
