defmodule Orkestra.Projector.GenServerRaiseTest do
  @moduledoc """
  Connection-free tests for the poison-event RESCUE path of
  `Orkestra.Projector.GenServer` (0.2.3).

  No EventStoreDB and no Postgres are required: a fake repo returns `nil` for the
  checkpoint (so the projector subscribes from -1), records the halt transaction
  so the dead-letter record can be inspected, and a fake event store makes the
  subscribe succeed. Events are then delivered by sending the projector a plain
  `%{global_position: n}` map — exactly the shape the runtime subscription
  pushes — so the whole retry/park lifecycle runs in-process.

  Regression target: an event whose projection RAISES (observed in the field: an
  `Ecto.ConstraintError` from a unique index the changeset did not declare, but
  also any bug in the user handler or the Elasticsearch dispatch) must NOT bubble
  up, kill the GenServer, and trip the host supervisor's restart intensity —
  which took the whole host application down in a crash-resubscribe-crash loop
  with the checkpoint stuck and the dead-letter table empty. A raise is a poison
  event: it must flow through the SAME lifecycle as value-errors — classify →
  retry with backoff → park to dead-letter + halt while staying alive and idle.
  """

  use ExUnit.Case, async: false

  alias Orkestra.Projection.DeadLetter
  alias Orkestra.Projector.GenServer, as: ProjectorGenServer

  # Repo stub: no checkpoint row (→ subscribe from -1) and a transaction/1 that
  # records every committed Ecto.Multi so the test can pull the dead-letter
  # struct back out. It succeeds unconditionally — no DB involved.
  defmodule RecordingRepo do
    use Agent

    def start_link(_ \\ nil) do
      Agent.start_link(fn -> [] end, name: __MODULE__)
    end

    def get_by(_schema, _clauses), do: nil

    def transaction(multi) do
      ops = Ecto.Multi.to_list(multi)
      Agent.update(__MODULE__, fn txns -> txns ++ [ops] end)
      {:ok, %{}}
    end

    # Extract every DeadLetter struct that was inserted across all recorded
    # transactions. Ecto may store the insert arg as a struct or a changeset;
    # handle both so the assertion is robust to Ecto internals.
    def dead_letters do
      Agent.get(__MODULE__, & &1)
      |> Enum.flat_map(fn ops ->
        for {:dead_letter, {:insert, arg, _opts}} <- ops,
            dl = normalize(arg),
            dl != nil,
            do: dl
      end)
    end

    defp normalize(%DeadLetter{} = dl), do: dl

    defp normalize(%Ecto.Changeset{data: %DeadLetter{} = dl, changes: changes}),
      do: struct(dl, changes)

    defp normalize(_), do: nil
  end

  # Storage adapter whose write/4 always RAISES. Counts invocations in an Agent
  # so the test can assert how many times the event was (re)attempted. Must NOT
  # export init/1 so init/1 goes straight to :load_checkpoint.
  defmodule RaisingStorage do
    use Agent

    @message "simulated projection boom (unique_violation)"

    def start_link(_ \\ nil) do
      Agent.start_link(fn -> 0 end, name: __MODULE__)
    end

    def calls, do: Agent.get(__MODULE__, & &1)
    def message, do: @message

    def write(_name, _event, _position, _opts) do
      Agent.update(__MODULE__, &(&1 + 1))
      raise RuntimeError, @message
    end
  end

  # Event store whose subscribe always succeeds, returning a plain reference
  # (InMemory-style handle → not monitored, never dies).
  defmodule OkEventStore do
    def subscribe_from_position(_all, _from, _subscriber), do: {:ok, make_ref()}
    def unsubscribe(_ref), do: :ok
  end

  # Fast backoff so the retry loop resolves within the test timeout.
  @fast_lifecycle %{max_retries: 2, backoff_base_ms: 5, backoff_cap_ms: 20}

  defp config do
    %{
      repo: RecordingRepo,
      projector_name: "raise_#{:erlang.unique_integer([:positive])}",
      storage_adapter: RaisingStorage,
      event_store: OkEventStore,
      lifecycle_config: @fast_lifecycle,
      adapter_opts: []
    }
  end

  defp event(position), do: %{global_position: position, type: "PoisonEvent", data: %{}}

  defp wait_until(max_ms \\ 2_000, fun) do
    deadline = System.monotonic_time(:millisecond) + max_ms
    poll(deadline, fun)
  end

  defp poll(deadline, fun) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      true ->
        Process.sleep(5)
        poll(deadline, fun)
    end
  end

  setup do
    {:ok, _} = start_supervised(RecordingRepo)
    {:ok, _} = start_supervised(RaisingStorage)
    :ok
  end

  test "a raise during projection is caught, retried with backoff, then parked to dead-letter + halted — the projector never crashes" do
    pid = start_supervised!({ProjectorGenServer, config()})

    # It subscribed from -1 (no crash during startup).
    assert :ok = wait_until(fn -> :sys.get_state(pid).subscription_ref != nil end)

    # Deliver the poison event: its projection raises on every attempt.
    send(pid, event(0))

    # It retries with backoff and eventually halts. With max_retries: 2 the event
    # is attempted twice (initial + 1 retry) before parking (mirrors the value-
    # error park test: attempt 1 → :retry, attempt 2 → :park).
    assert :ok = wait_until(fn -> :sys.get_state(pid).halted end)

    # CRUCIAL: the GenServer stayed alive through the raises — no crash, no stop.
    assert Process.alive?(pid)

    state = :sys.get_state(pid)
    assert state.halted
    # Attempts counter reset after halt.
    assert state.attempts == 0

    # The event was attempted exactly max_retries times (1 initial + 1 retry),
    # proving the raise flowed through the retry lifecycle rather than crashing.
    assert RaisingStorage.calls() == 2

    # The exception was parked to the dead-letter store with its message AND the
    # stacktrace (Exception.format/3), and the attempt count.
    [dead_letter] = RecordingRepo.dead_letters()
    assert dead_letter.position == 0
    assert dead_letter.attempts == 2
    assert dead_letter.error =~ RaisingStorage.message()
    # The stacktrace is preserved in the dead-letter record.
    assert dead_letter.error =~ "(RuntimeError)"
    assert dead_letter.error =~ "gen_server.ex"
  end

  test "once halted, subsequent events are discarded — the poison raise does not fire again" do
    pid = start_supervised!({ProjectorGenServer, config()})
    assert :ok = wait_until(fn -> :sys.get_state(pid).subscription_ref != nil end)

    send(pid, event(0))
    assert :ok = wait_until(fn -> :sys.get_state(pid).halted end)

    calls_after_halt = RaisingStorage.calls()

    # A later event must be discarded by the halted clause — write/4 (and thus
    # the raise) must NOT be invoked again.
    send(pid, event(1))
    Process.sleep(100)

    assert Process.alive?(pid)
    assert :sys.get_state(pid).halted
    assert RaisingStorage.calls() == calls_after_halt
  end
end
