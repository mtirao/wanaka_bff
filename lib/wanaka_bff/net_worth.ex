defmodule WanakaBff.NetWorth do
  @moduledoc """
  Builds the SPA's `NetWorthSummary` (`GET /api/net-worth?currency=`) from the
  user's assets and valuations in wanaka_financial.

  Same semantics as the SPA's former mock:
  - totals and `byCategory` use each item's current value, converted to `currency`;
  - `history` has one point per date on which any valuation exists; on each date
    every item counts at its latest valuation on or before that date (0 before
    its first);
  - all amounts use **today's** rates; items in a currency without a rate are
    left out of everything and listed in `missingRates`.
  """

  alias WanakaBff.Fx

  @spec summarize([map()], [map()], String.t(), Fx.rates()) :: map()
  def summarize(assets, valuations, currency, fx) do
    by_asset = Enum.group_by(valuations, & &1["assetId"])

    {items, missing} =
      Enum.reduce(assets, {[], MapSet.new()}, fn asset, {items, missing} ->
        case Fx.factor(asset["currency"], fx) do
          nil ->
            {items, MapSet.put(missing, asset["currency"])}

          factor ->
            history =
              by_asset
              |> Map.get(asset["id"], [])
              |> Enum.sort_by(&{&1["valuedAt"], &1["createdAt"]}, :desc)

            {[%{asset: asset, factor: factor, history: history} | items], missing}
        end
      end)

    items = Enum.reverse(items)

    {assets_total, debts_total} =
      split_sum(items, &(number(&1.asset["currentValue"]) * &1.factor))

    by_category =
      items
      |> Enum.group_by(& &1.asset["category"])
      |> Enum.map(fn {category, group} ->
        %{
          kind: hd(group).asset["kind"],
          category: category,
          value:
            round2(Enum.sum(Enum.map(group, &(number(&1.asset["currentValue"]) * &1.factor)))),
          count: length(group)
        }
      end)
      |> Enum.sort_by(& &1.value, :desc)

    dates =
      items
      |> Enum.flat_map(fn i -> Enum.map(i.history, & &1["valuedAt"]) end)
      |> Enum.uniq()
      |> Enum.sort()

    history =
      Enum.map(dates, fn date ->
        {a, l} = split_sum(items, &(value_on(&1.history, date) * &1.factor))
        %{date: date, assets: round2(a), liabilities: round2(l), netWorth: round2(a - l)}
      end)

    %{
      currency: currency,
      asOf: List.last(dates),
      totalAssets: round2(assets_total),
      totalLiabilities: round2(debts_total),
      netWorth: round2(assets_total - debts_total),
      assetCount: Enum.count(items, &(&1.asset["kind"] == "asset")),
      liabilityCount: Enum.count(items, &(&1.asset["kind"] == "liability")),
      byCategory: by_category,
      history: history,
      missingRates: missing |> MapSet.to_list() |> Enum.sort(),
      fx: %{asOf: fx.asOf, source: fx.source}
    }
  end

  # {sum over assets, sum over liabilities} of fun.(item)
  defp split_sum(items, fun) do
    Enum.reduce(items, {0.0, 0.0}, fn item, {a, l} ->
      if item.asset["kind"] == "liability", do: {a, l + fun.(item)}, else: {a + fun.(item), l}
    end)
  end

  # history is newest first; YYYY-MM-DD strings compare chronologically
  defp value_on(history, date) do
    case Enum.find(history, &(&1["valuedAt"] <= date)) do
      nil -> 0.0
      v -> number(v["value"])
    end
  end

  defp number(n) when is_number(n), do: n * 1.0
  defp number(_), do: 0.0

  defp round2(x), do: Float.round(x * 1.0, 2)
end
