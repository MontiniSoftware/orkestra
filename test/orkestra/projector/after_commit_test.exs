defmodule Orkestra.Projector.AfterCommitTest do
  @moduledoc """
  `after_commit/2` of Postgres projectors (0.2.5): called by the projector
  GenServer only after the read-model transaction committed, with the
  `:read_model_*` changes; never on a failed transaction; an exception in it is
  swallowed. `Orkestra.Projector.apply_inline/3` runs handler, transaction and
  callback synchronously. No database: the repo is a stub.
  """
  use ExUnit.Case, async: false

  alias Orkestra.Projector.GenServer, as: ProjectorGenServer

  defmodule Placed do
    @moduledoc false
    defstruct [:id, :type, :data, :global_position]
  end

  # Commits (or fails, when told so) and returns the Multi's steps as changes.
  defmodule StubRepo do
    use Agent

    def start_link(_ \\ nil), do: Agent.start_link(fn -> :ok end, name: __MODULE__)
    def fail_next, do: Agent.update(__MODULE__, fn _ -> :fail end)
    def get_by(_schema, _clauses), do: nil

    def transaction(multi) do
      case Agent.get_and_update(__MODULE__, fn mode -> {mode, :ok} end) do
        :fail ->
          {:error, :read_model_insert, :boom, %{}}

        :ok ->
          changes = multi |> Ecto.Multi.to_list() |> Map.new(fn {name, _op} -> {name, :done} end)
          {:ok, changes}
      end
    end
  end

  defmodule OkStorage do
    def write(_name, _event, _position, _opts),
      do: {:ok, Ecto.Multi.put(Ecto.Multi.new(), :read_model_insert, :row)}
  end

  defmodule OkEventStore do
    def subscribe_from_position(_all, _from, _subscriber), do: {:ok, make_ref()}
    def unsubscribe(_ref), do: :ok
  end

  defmodule InlineProjector do
    use Orkestra.Projector, repo: Orkestra.Projector.AfterCommitTest.StubRepo

    project(Orkestra.Projector.AfterCommitTest.Placed, fn event, multi ->
      Ecto.Multi.put(multi, :read_model_order, event.data)
    end)

    def after_commit(event, changes) do
      send(:persistent_term.get({__MODULE__, :owner}), {:after_commit, event.type, changes})
    end
  end

  setup do
    {:ok, _} = start_supervised(StubRepo)
    :ok
  end

  defp start_projector(after_commit) do
    config = %{
      repo: StubRepo,
      projector_name: "after_commit_#{:erlang.unique_integer([:positive])}",
      storage_adapter: OkStorage,
      event_store: OkEventStore,
      lifecycle_config: %{max_retries: 0, backoff_base_ms: 5, backoff_cap_ms: 10},
      adapter_opts: [after_commit: after_commit]
    }

    pid = start_supervised!({ProjectorGenServer, config})
    wait(fn -> :sys.get_state(pid).subscription_ref != nil end)
    pid
  end

  defp wait(fun, deadline \\ System.monotonic_time(:millisecond) + 1_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("timeout")
      true -> Process.sleep(5) && wait(fun, deadline)
    end
  end

  test "the GenServer calls after_commit after the commit, with the read-model changes only" do
    test = self()
    pid = start_projector(fn event, changes -> send(test, {:committed, event.global_position, changes}) end)

    send(pid, %{global_position: 1, type: "placed", data: %{}})
    assert_receive {:committed, 1, %{read_model_insert: :done} = changes}
    refute Map.has_key?(changes, :checkpoint)
  end

  test "no after_commit when the transaction fails" do
    test = self()
    pid = start_projector(fn _event, _changes -> send(test, :committed) end)

    StubRepo.fail_next()
    send(pid, %{global_position: 1, type: "placed", data: %{}})
    refute_receive :committed, 100
    assert Process.alive?(pid)
  end

  test "an exception in after_commit is logged, the projector goes on" do
    test = self()

    pid =
      start_projector(fn event, _changes ->
        if event.global_position == 1, do: raise("notify failed"), else: send(test, {:committed, 2})
      end)

    ExUnit.CaptureLog.capture_log(fn ->
      send(pid, %{global_position: 1, type: "placed", data: %{}})
      send(pid, %{global_position: 2, type: "placed", data: %{}})
      assert_receive {:committed, 2}
    end)

    assert Process.alive?(pid)
  end

  test "apply_inline runs the handler, the transaction and after_commit" do
    :persistent_term.put({InlineProjector, :owner}, self())
    event = %Placed{type: inspect(Placed), data: %{id: "o1"}, global_position: 0}

    assert {:ok, %{read_model_order: :done}} = Orkestra.Projector.apply_inline(InlineProjector, event)
    assert_receive {:after_commit, _type, %{read_model_order: :done}}
    assert :skip = Orkestra.Projector.apply_inline(InlineProjector, %{type: "other", data: %{}})
  end

  test "a projector without after_commit gets the no-op default, wired in its child spec" do
    defmodule PlainProjector do
      use Orkestra.Projector, repo: Orkestra.Projector.AfterCommitTest.StubRepo
    end

    assert PlainProjector.after_commit(%{}, %{}) == :ok
    %{start: {_, _, [config]}} = PlainProjector.child_spec([])
    assert is_function(config.adapter_opts[:after_commit], 2)
  end
end
