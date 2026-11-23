defmodule Sfumato.GitHub.ClientTest do
  use ExUnit.Case, async: true

  alias Sfumato.GitHub.Client

  @now 1_800_000_000

  describe "rate_limit_wait/3" do
    test "limite secondaire : attend le délai de retry-after" do
      assert {:wait, 31_000, reset} =
               Client.rate_limit_wait(%{"retry-after" => ["30"]}, %{}, @now)

      assert DateTime.to_unix(reset) == @now + 30
    end

    test "limite principale épuisée : attend la remise à zéro" do
      headers = %{"x-ratelimit-remaining" => ["0"], "x-ratelimit-reset" => ["#{@now + 42}"]}
      assert {:wait, 43_000, reset} = Client.rate_limit_wait(headers, %{}, @now)
      assert DateTime.to_unix(reset) == @now + 42
    end

    test "remise à zéro déjà passée : réessaie presque tout de suite" do
      headers = %{"x-ratelimit-remaining" => ["0"], "x-ratelimit-reset" => ["#{@now - 5}"]}
      assert {:wait, 1_000, _} = Client.rate_limit_wait(headers, %{}, @now)
    end

    test "message de limite sans en-tête : attend une minute" do
      body = %{"message" => "You have exceeded a secondary rate limit."}
      assert {:wait, 61_000, _} = Client.rate_limit_wait(%{}, body, @now)
    end

    test "un vrai refus d'accès n'est pas une limite" do
      headers = %{"x-ratelimit-remaining" => ["4999"]}
      body = %{"message" => "Resource not accessible by integration"}
      assert Client.rate_limit_wait(headers, body, @now) == :not_rate_limited
    end
  end

  test "describe_error/1 donne l'heure locale de remise à zéro" do
    assert Client.describe_error({:rate_limited, DateTime.from_unix!(@now)}) =~
             ~r/^limite de l'API GitHub atteinte, réessaie après \d\d:\d\d$/

    assert Client.describe_error(:not_found) == "introuvable"
    assert Client.describe_error({:http, 500}) == "erreur HTTP 500"
  end
end
