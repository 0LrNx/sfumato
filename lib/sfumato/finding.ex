defmodule Sfumato.Finding do
  @moduledoc "Une fuite d'information détectée par un check."

  @enforce_keys [:check, :severity, :title]
  defstruct [:check, :severity, :title, detail: "", fix: ""]

  @type severity :: :low | :medium | :high
  @type t :: %__MODULE__{
          check: atom(),
          severity: severity(),
          title: String.t(),
          detail: String.t(),
          fix: String.t()
        }
end
