defmodule WanakaBff.LB.CircuitBreaker do
  @moduledoc """
  Pure state-transition helpers for per-backend circuit breaking and EWMA latency.
  """

  alias WanakaBff.LB.Backend

  @doc """
  Records a successful upstream call, closing any `:half_open` circuit and updating EWMA latency.
  """
  @spec on_success(Backend.t(), number(), float()) :: Backend.t()
  def on_success(%Backend{} = backend, latency_ms, alpha) do
    %Backend{
      backend
      | circuit: :closed,
        consecutive_failures: 0,
        consecutive_successes: backend.consecutive_successes + 1,
        opened_at_ms: nil,
        last_error: nil,
        ewma_latency_ms: update_ewma(backend.ewma_latency_ms, latency_ms, alpha)
    }
  end

  @doc """
  Records a failed upstream call and opens the circuit when the failure threshold is reached.
  """
  @spec on_failure(Backend.t(), term(), number() | nil, pos_integer(), integer(), float()) ::
          Backend.t()
  def on_failure(%Backend{} = backend, reason, latency_ms, failure_threshold, now_ms, alpha) do
    next_failures = backend.consecutive_failures + 1

    ewma =
      if is_number(latency_ms) do
        update_ewma(backend.ewma_latency_ms, latency_ms, alpha)
      else
        backend.ewma_latency_ms
      end

    should_open? = backend.circuit == :half_open or next_failures >= failure_threshold

    %Backend{
      backend
      | consecutive_failures: next_failures,
        consecutive_successes: 0,
        last_error: reason,
        ewma_latency_ms: ewma,
        circuit: if(should_open?, do: :open, else: backend.circuit),
        opened_at_ms: if(should_open?, do: now_ms, else: backend.opened_at_ms)
    }
  end

  @doc """
  Transitions an `:open` circuit to `:half_open` after the cooldown window elapses.
  """
  @spec maybe_half_open(Backend.t(), pos_integer(), integer()) :: Backend.t()
  def maybe_half_open(
        %Backend{circuit: :open, opened_at_ms: opened_at} = backend,
        cooldown_ms,
        now_ms
      )
      when is_integer(opened_at) do
    if now_ms - opened_at >= cooldown_ms do
      %Backend{backend | circuit: :half_open, consecutive_failures: 0}
    else
      backend
    end
  end

  def maybe_half_open(%Backend{} = backend, _cooldown_ms, _now_ms), do: backend

  defp update_ewma(prev_ms, sample_ms, _alpha) when prev_ms == 0, do: sample_ms * 1.0

  defp update_ewma(prev_ms, sample_ms, alpha) do
    alpha * sample_ms + (1.0 - alpha) * prev_ms
  end
end
