defmodule Sfumato.Check do
  @moduledoc """
  Interface commune des vérifications. Un module = un type de fuite.

  En plus des findings, un check décrit sa couverture :
    * `notes` : ce qui a été vérifié (affiché dans l'écran Couverture) ;
    * `problems` : ce qui n'a pas pu l'être. Le scanner en fait un finding,
      pour qu'un scan incomplet ne s'affiche jamais comme « aucune fuite ».
  """

  alias Sfumato.Finding

  @type coverage :: %{notes: [String.t()], problems: [String.t()]}

  @callback name() :: atom()
  @callback run(user :: String.t()) :: {:ok, [Finding.t()], coverage()} | {:error, term()}
end
