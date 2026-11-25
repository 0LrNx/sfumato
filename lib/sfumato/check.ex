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

  @doc "Identifiant du check, repris dans `Finding.check`."
  @callback name() :: atom()

  @doc """
  Vérifie le compte `user`. `{:error, raison}` si le check n'a rien pu
  vérifier ; un échec partiel va dans `problems`.
  """
  @callback run(user :: String.t()) :: {:ok, [Finding.t()], coverage()} | {:error, term()}
end
