defmodule Sfumato.Check do
  @moduledoc "Interface commune des vérifications. Un module = un type de fuite."

  alias Sfumato.Finding

  @callback name() :: atom()
  @callback run(user :: String.t()) :: {:ok, [Finding.t()]} | {:error, term()}
end
