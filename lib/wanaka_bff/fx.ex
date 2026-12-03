defmodule WanakaBff.Fx do
  @moduledoc """
  Exchange rates for the SPA (`GET /api/fx/rates`) and the net-worth summary.

  Rates come from the `:fx` config (`per_usd`: units of each currency per 1 USD),
  re-based to the requested currency. They are **fixed sample rates**, not market
  data — a real provider (and caching) belongs here later.
  """

  @type rates :: %{
          base: String.t(),
          asOf: String.t(),
          source: String.t(),
          rates: %{String.t() => float()}
        }

  @doc "Rates for `base`: `rates[X]` = units of X per 1 `base`. Unknown base → empty rates."
  @spec rates(String.t()) :: rates()
  def rates(base) do
    cfg = Application.get_env(:wanaka_bff, :fx, [])
    per_usd = Keyword.get(cfg, :per_usd, %{"USD" => 1.0})

    rates =
      case Map.get(per_usd, base) do
        nil -> %{}
        base_per_usd -> Map.new(per_usd, fn {code, rate} -> {code, rate / base_per_usd} end)
      end

    %{
      base: base,
      asOf: Date.utc_today() |> Date.to_iso8601(),
      source: Keyword.get(cfg, :source, "Sample rates"),
      rates: rates
    }
  end

  @doc "Factor converting 1 unit of `from` into the rates' base currency, or nil when unknown."
  @spec factor(String.t(), rates()) :: float() | nil
  def factor(from, %{base: base, rates: rates}) do
    cond do
      from == base -> 1.0
      is_number(rates[from]) and rates[from] > 0 -> 1.0 / rates[from]
      true -> nil
    end
  end
end
