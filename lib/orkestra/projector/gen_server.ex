defmodule Orkestra.Projector.GenServer do
  @moduledoc """
  Runtime GenServer for Orkestra projection subsystem.

  Subscribes to the event store from the persisted checkpoint position, applies
  pushed events strictly sequentially (one per `handle_info` — OTP mailbox
  guarantees in-order, single-consumer processing — PROJ-04), commits the
  read-model write and the checkpoint upsert atomically in a single
  `Ecto.Multi` transaction (STORE-03), retries failed events with exponential
  backoff via `Process.send_after`, and parks exhausted events to dead-letter
  while staying alive in an idle halted state (ERR-04).

  ## Start Configuration

  Pass a map with the following keys when starting the GenServer:

      %{
        repo:             MyApp.OrderProjection.Repo,   # per-projection Ecto.Repo
        projector_name:   "MyApp.OrderProjection",      # unique string identifier
        storage_adapter:  Orkestra.Projection.Storage.Postgres,  # Storage behaviour
        event_store:      Orkestra.EventStore.InMemory,  # EventStore behaviour
        lifecycle_config: %{max_retries: 5, backoff_base_ms: 500, backoff_cap_ms: 30_000},
        adapter_opts:     [handler: &my_handler/3]       # forwarded to storage_adapter.write/4
      }

  An optional `:name` key sets the GenServer registered name.

  ## Deferred Init

  `init/1` does **not** call the Repo directly. Instead it enqueues a
  `:load_checkpoint` message so callers (e.g., tests) can call
  `Ecto.Adapters.SQL.Sandbox.allow/3` after `start_supervised!/1` returns but
  before the GenServer processes its first mailbox message (RESEARCH Pitfall 1).

  ## Halt Behaviour

  A halted projector discards incoming events and stays alive — it never
  returns a `stop` tuple from `handle_info`. This avoids supervisor restart
  loops and keeps the halted status observable via the persisted
  `projection_checkpoints` row.

  ## Step Name Convention

  The GenServer's checkpoint Multi steps are named `:checkpoint`,
  `:halted_checkpoint`, and `:dead_letter`. The injected storage adapter must
  use `:read_model_`-prefixed step names to prevent `Ecto.Multi.append/2` name
  clashes (RESEARCH Pitfall 2).
  """

  use GenServer

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  alias Orkestra.Projector.Lifecycle
  alias Orkestra.Telemetry, as: OTel
  alias Orkestra.Projection.{Checkpoint, DeadLetter}

  @typedoc """
  Internal GenServer state.

  All fields except the runtime fields (`subscription_ref`, `attempts`, `halted`)
  are populated from the start config and are immutable for the lifetime of the
  process.
  """
  @type state :: %{
          repo: module(),
          projector_name: String.t(),
          storage_adapter: module(),
          event_store: module(),
          lifecycle_config: Lifecycle.config(),
          adapter_opts: keyword(),
          subscription_ref: reference() | pid() | nil,
          subscription_monitor_ref: reference() | nil,
          subscribe_attempts: non_neg_integer(),
          attempts: non_neg_integer(),
          halted: boolean(),
          writes_paused: boolean(),
          last_seen_position: non_neg_integer() | nil,
          rebuild_total: non_neg_integer() | nil,
          rebuild_events_replayed: non_neg_integer(),
          es_buffer: list(),
          es_batch_size: non_neg_integer(),
          es_mode: :live | :catching_up
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Starts the Projector GenServer linked to the calling process.

  `config` must be a map with the keys listed in the module doc. Pass an
  optional `:name` key to register the process under a name.
  """
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(%{} = config) do
    {name_opt, config} = Map.pop(config, :name)
    opts = if name_opt, do: [name: name_opt], else: []
    GenServer.start_link(__MODULE__, config, opts)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @doc false
  @impl GenServer
  def init(config) do
    state = %{
      repo: Map.fetch!(config, :repo),
      projector_name: Map.fetch!(config, :projector_name),
      storage_adapter: Map.fetch!(config, :storage_adapter),
      event_store: Map.fetch!(config, :event_store),
      lifecycle_config:
        Map.get(config, :lifecycle_config, %{
          max_retries: 5,
          backoff_base_ms: 500,
          backoff_cap_ms: 30_000
        }),
      adapter_opts: Map.get(config, :adapter_opts, []),
      subscription_ref: nil,
      subscription_monitor_ref: nil,
      subscribe_attempts: 0,
      attempts: 0,
      halted: false,
      writes_paused: false,
      last_seen_position: nil,
      rebuild_total: Map.get(config, :rebuild_total, nil),
      rebuild_events_replayed: 0,
      es_buffer: [],
      es_batch_size: Map.get(config, :es_batch_size, 500),
      es_mode: if(Map.get(config, :rebuild_total), do: :catching_up, else: :live)
    }

    # Defer all Repo/HTTP calls. If the storage adapter exports init/1
    # (e.g. Storage.Elasticsearch), send :init_adapter first so it can perform
    # engine detection and index creation before the checkpoint is loaded.
    # This preserves the Sandbox.allow/3 window for tests (RESEARCH Pitfall 1).
    #
    # `Code.ensure_loaded?/1` is required: `function_exported?/3` returns false
    # for a not-yet-loaded module (and does not force-load it). In dev/test,
    # lazy module loading means the storage adapter may be unloaded at projector
    # start, which would silently skip adapter init — leaving an ES read model
    # to land in an auto-created plain index instead of the schema's alias +
    # versioned index (a real bug surfaced by the integration suite).
    storage_adapter = Map.fetch!(config, :storage_adapter)

    if Code.ensure_loaded?(storage_adapter) and function_exported?(storage_adapter, :init, 1) do
      send(self(), :init_adapter)
    else
      send(self(), :load_checkpoint)
    end

    {:ok, state}
  end

  @doc false
  @impl GenServer
  def handle_call(:pause_writes, _from, state) do
    Logger.info("Projector writes paused for rebuild",
      projector: state.projector_name,
      orkestra: :projector
    )

    {:reply, :ok, %{state | writes_paused: true}}
  end

  @doc false
  @impl GenServer
  def handle_call(:resume_writes, _from, state) do
    # Demonitor the old relay first (with :flush) so its imminent teardown DOWN
    # message does not reach the :DOWN clause and trigger a spurious re-subscribe.
    if state.subscription_monitor_ref do
      Process.demonitor(state.subscription_monitor_ref, [:flush])
    end

    # Unsubscribe from the old subscription if active (RBLD-03)
    if state.subscription_ref && function_exported?(state.event_store, :unsubscribe, 1) do
      state.event_store.unsubscribe(state.subscription_ref)
    end

    Logger.info("Projector writes resumed — resubscribing from checkpoint",
      projector: state.projector_name,
      orkestra: :projector
    )

    # Trigger checkpoint reload which will resubscribe from the current
    # (reset) checkpoint position. The Mix task resets the checkpoint to -1
    # before calling :resume_writes, so the GenServer replays from 0.
    send(self(), :load_checkpoint)

    {:reply, :ok,
     %{
       state
       | writes_paused: false,
         subscription_ref: nil,
         subscription_monitor_ref: nil,
         subscribe_attempts: 0,
         es_buffer: [],
         es_mode: :live
     }}
  end

  @doc false
  @impl GenServer
  def handle_info(:init_adapter, state) do
    case state.storage_adapter.init(state.adapter_opts) do
      {:ok, %{engine: engine}} ->
        # Write detected engine back into adapter_opts so that commit_es_single_doc
        # and flush_es_buffer use the correct engine atom in OTel spans (T-08-03).
        new_adapter_opts = Keyword.put(state.adapter_opts, :engine, engine)
        send(self(), :load_checkpoint)
        {:noreply, %{state | adapter_opts: new_adapter_opts}}

      {:ok, _adapter_state} ->
        # init/1 succeeded but returned no engine — proceed without engine update
        send(self(), :load_checkpoint)
        {:noreply, state}

      {:error, reason} ->
        # Do NOT log adapter_opts (credential risk T-08-02)
        Logger.error("Projector adapter init failed",
          projector: state.projector_name,
          reason: inspect(reason),
          orkestra: :projector
        )

        {:stop, {:adapter_init_failed, reason}, state}
    end
  end

  @doc false
  @impl GenServer
  def handle_info(:load_checkpoint, state) do
    %{repo: repo, projector_name: projector_name} = state

    case repo.get_by(Checkpoint, projector_name: projector_name) do
      nil ->
        # No checkpoint yet — replay from the beginning (position -1 → exclusive > gives 0+)
        subscribe_from(-1, "no prior checkpoint", state)

      %Checkpoint{halted: true} = checkpoint ->
        # Projector was halted — do NOT subscribe; stay idle until resolved
        Logger.warning("Projector started in halted state — discarding events until resolved",
          projector: projector_name,
          last_position: checkpoint.last_position,
          orkestra: :projector
        )

        {:noreply, %{state | halted: true}}

      %Checkpoint{last_position: last_position} ->
        # Resume from checkpoint (exclusive > semantics — D-01)
        subscribe_from(last_position, "resuming from checkpoint", state)
    end
  end

  # The subscription relay (EventStoreDB adapter) went down — e.g. the Spear
  # connection dropped AFTER a successful subscribe, so the relay received an
  # `{:eos, _, _}` and exited. Without this monitor the projector would hold a
  # dead relay pid and stay deaf forever. Re-derive the position from the
  # persisted checkpoint and resubscribe (with backoff on failure). Guarded on
  # the stored monitor ref so a stale/foreign DOWN cannot trigger it.
  @doc false
  @impl GenServer
  def handle_info(
        {:DOWN, monitor_ref, :process, _pid, reason},
        %{subscription_monitor_ref: monitor_ref} = state
      )
      when is_reference(monitor_ref) do
    Logger.warning("Projector subscription relay went down — resubscribing",
      projector: state.projector_name,
      reason: inspect(reason),
      orkestra: :projector
    )

    # Reset the subscribe backoff counter: this is a fresh outage, retry promptly
    # and let subscribe failures re-apply backoff from scratch.
    send(self(), :load_checkpoint)

    {:noreply,
     %{state | subscription_ref: nil, subscription_monitor_ref: nil, subscribe_attempts: 0}}
  end

  # Discard events when halted — log and return without touching the Repo
  @doc false
  @impl GenServer
  def handle_info(%{global_position: position} = _event, %{halted: true} = state) do
    Logger.warning("Projector is halted — discarding event",
      projector: state.projector_name,
      position: position,
      orkestra: :projector
    )

    {:noreply, %{state | last_seen_position: position}}
  end

  # Discard events when writes are paused for rebuild (RBLD-03).
  # Events accumulate in the mailbox but are not processed. After resume,
  # the GenServer resubscribes from the reset checkpoint and replays everything.
  @doc false
  @impl GenServer
  def handle_info(%{global_position: _position} = _event, %{writes_paused: true} = state) do
    {:noreply, state}
  end

  # Normal event processing
  @doc false
  @impl GenServer
  def handle_info(%{global_position: _} = event, state) do
    apply_event(event, %{state | last_seen_position: event.global_position})
  end

  # Retry: re-attempt the same event after a scheduled delay
  @doc false
  @impl GenServer
  def handle_info({:retry_event, event}, state) do
    apply_event(event, state)
  end

  @doc false
  @impl GenServer
  def terminate(_reason, %{es_buffer: [_ | _]} = state) do
    # Best-effort flush of remaining buffered ES operations before shutdown.
    # Ensures partial batches are not silently dropped on graceful termination.
    flush_es_buffer_on_terminate(state)
    # Delegate to the unsubscribe clause (with cleared buffer so no recursion)
    terminate(:shutdown, %{state | es_buffer: []})
  end

  def terminate(_reason, %{event_store: event_store, subscription_ref: ref})
      when is_reference(ref) do
    # Clean up the subscription if the adapter exports unsubscribe/1
    if function_exported?(event_store, :unsubscribe, 1) do
      event_store.unsubscribe(ref)
    end

    :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Resilient subscribe. A transiently-unreachable event store (e.g. Spear
  # returning `{:error, :closed}` while the EventStoreDB connection is down)
  # must NOT crash the projector or its supervisor: previously the hard match
  # `{:ok, ref} = ...` raised a MatchError, crash-looping the projector until
  # the host application exceeded its supervisor restart intensity and exited.
  #
  # Instead we treat a subscribe failure like Spear.Connection treats a dropped
  # connection: log a warning and retry with capped exponential backoff, staying
  # alive. When the store comes back the subscription starts and the projector
  # resumes from the checkpoint.
  #
  # RETRY BUDGET — this uses a SEPARATE `subscribe_attempts` counter and retries
  # INFINITELY (backoff capped at `backoff_cap_ms`, default 30s). It deliberately
  # does NOT consume `lifecycle_config.max_retries` — that budget classifies a
  # *poison event* (bad data) and, once exhausted, parks it to dead-letter and
  # halts. A subscribe failure is an *infrastructure outage* with no event to
  # blame and can last minutes; parking/halting on it would be wrong. We reuse
  # only the backoff shape (`Lifecycle.next_delay/2`, base*2^n capped) for delay
  # computation, not the classify/park machinery.
  defp subscribe_from(from_position, reason_label, state) do
    %{event_store: event_store, projector_name: projector_name} = state

    case event_store.subscribe_from_position(:all, from_position, self()) do
      {:ok, ref} ->
        # EventStoreDB returns the relay PID; InMemory returns a plain reference.
        # Monitor the relay so we notice if the Spear connection drops the
        # subscription AFTER it was established (relay exits on {:eos, _, _}).
        # A plain reference (InMemory) is not monitorable and never dies, so we
        # skip it.
        monitor_ref = if is_pid(ref), do: Process.monitor(ref), else: nil

        Logger.info("Projector subscribed (#{reason_label})",
          projector: projector_name,
          last_position: from_position,
          orkestra: :projector
        )

        {:noreply,
         %{
           state
           | subscription_ref: ref,
             subscription_monitor_ref: monitor_ref,
             subscribe_attempts: 0,
             halted: false
         }}

      {:error, reason} ->
        new_attempts = state.subscribe_attempts + 1
        # Backoff indexed by the pre-increment attempt: first failure → base.
        delay = Lifecycle.next_delay(state.subscribe_attempts, state.lifecycle_config)

        Logger.warning("Projector subscribe failed — retrying with backoff",
          projector: projector_name,
          last_position: from_position,
          reason: inspect(reason),
          subscribe_attempts: new_attempts,
          delay_ms: delay,
          orkestra: :projector
        )

        :telemetry.execute(
          [:orkestra, :projector, :subscribe_retry],
          %{subscribe_attempts: new_attempts, delay_ms: delay},
          %{projector_name: projector_name, reason: inspect(reason)}
        )

        # Re-read the checkpoint on the next tick so the position is always
        # re-derived from the source of truth (and the halted branch is honoured
        # if the projector was halted meanwhile).
        Process.send_after(self(), :load_checkpoint, delay)

        {:noreply,
         %{
           state
           | subscription_ref: nil,
             subscription_monitor_ref: nil,
             subscribe_attempts: new_attempts
         }}
    end
  end

  @doc false
  # Calls a projector's after_commit/2 once its read-model transaction has
  # committed. A failure here is logged and swallowed: the read model and the
  # checkpoint are already durable, so a notification problem must never send
  # the event back through retry / dead-letter.
  @spec run_after_commit((map(), map() -> any()) | nil, map(), map(), String.t()) :: :ok
  def run_after_commit(nil, _event, _changes, _projector_name), do: :ok

  def run_after_commit(fun, event, changes, projector_name) when is_function(fun, 2) do
    fun.(event, read_model_changes(changes))
    :ok
  rescue
    exception ->
      Logger.warning("Projector after_commit raised (read model already committed)",
        projector: projector_name,
        position: Map.get(event, :global_position),
        error: Exception.message(exception),
        orkestra: :projector
      )

      :ok
  end

  # Only the projector's own `:read_model_*` steps (not the checkpoint).
  defp read_model_changes(changes) when is_map(changes) do
    Map.filter(changes, fn {step, _} -> read_model_step?(step) end)
  end

  defp read_model_changes(_), do: %{}

  defp read_model_step?(step) when is_atom(step),
    do: String.starts_with?(Atom.to_string(step), "read_model_")

  defp read_model_step?({step, _}) when is_atom(step), do: read_model_step?(step)
  defp read_model_step?(_), do: false

  # Core event-application entry (shared by normal delivery and retry).
  #
  # A raise during projection — e.g. an `Ecto.ConstraintError` from a unique
  # index the changeset did not declare, a bug in the user event handler, or a
  # failure inside the Elasticsearch `__handle_es__` dispatch / `Snap` call — is
  # a POISON EVENT. It must NOT bubble up, kill the GenServer, and trip the host
  # supervisor's restart intensity (which previously took the whole application
  # down in a crash-resubscribe-crash loop with the checkpoint stuck at N-1 and
  # the dead-letter table empty). We catch the exception here and route it
  # through the SAME lifecycle as value-errors: classify -> retry with backoff
  # -> park to dead-letter + halt while staying alive and idle.
  #
  # Only `rescue` (exceptions) is used. System exits (`:shutdown`, `:kill`,
  # supervisor teardown, `Process.exit/2`) and `throw`s are deliberately NOT
  # caught and keep propagating normally, so orderly shutdown is unaffected.
  defp apply_event(event, state) do
    do_apply_event(event, state)
  rescue
    exception ->
      stacktrace = __STACKTRACE__
      formatted = Exception.format(:error, exception, stacktrace)

      Logger.error(
        "Projector event application raised — routing to retry/dead-letter lifecycle",
        projector: state.projector_name,
        position: event.global_position,
        error: Exception.message(exception),
        exception: inspect(exception.__struct__),
        stacktrace: formatted,
        orkestra: :projector
      )

      # Carry the formatted exception (message + stacktrace) as the reason so it
      # lands verbatim in the dead-letter `error` column via describe_reason/1.
      handle_failure(event, {:projection_raised, formatted}, state)
  end

  # Core event-application logic (shared by normal delivery and retry)
  defp do_apply_event(event, state) do
    %{
      repo: repo,
      projector_name: projector_name,
      storage_adapter: storage_adapter,
      adapter_opts: adapter_opts
    } = state

    position = event.global_position

    Tracer.with_span "orkestra.projector.apply_event",
      attributes: OTel.projector_span_attrs(projector_name, event, position) do
      case storage_adapter.write(projector_name, event, position, adapter_opts) do
        {:ok, %{action: :index} = es_op} ->
          # ES path — live single-doc write or catch-up bulk accumulation
          apply_es_event(event, es_op, position, state)

        {:ok, %{action: :skip}} ->
          # ES skip — no document to write, but checkpoint must still advance
          update_es_checkpoint_only(event, position, state)

        {:ok, read_model_multi} ->
          # Postgres path (Ecto.Multi) — unchanged
          now = DateTime.utc_now()

          checkpoint = %Checkpoint{
            projector_name: projector_name,
            last_position: position,
            halted: false,
            updated_at: now
          }

          checkpoint_multi =
            Ecto.Multi.new()
            |> Ecto.Multi.insert(:checkpoint, checkpoint,
              on_conflict: [set: [last_position: position, halted: false, updated_at: now]],
              conflict_target: :projector_name
            )

          # Read-model Multi first, checkpoint second — argument order matters (RESEARCH Pitfall 3)
          combined = Ecto.Multi.append(read_model_multi, checkpoint_multi)

          case repo.transaction(combined) do
            {:ok, changes} ->
              Logger.debug("Projector applied event",
                projector: projector_name,
                position: position,
                orkestra: :projector
              )

              # The read model is committed: now (and only now) the projector's
              # after_commit/2 may tell the world, e.g. broadcast on PubSub.
              run_after_commit(state.adapter_opts[:after_commit], event, changes, projector_name)

              # TEL-02: Emit lag metric after successful commit so operators can
              # monitor how far behind this projector is from the latest event.
              lag = (state.last_seen_position || position) - position

              :telemetry.execute(
                [:orkestra, :projector, :lag],
                %{lag: lag},
                %{projector_name: projector_name}
              )

              # TEL-03: Emit rebuild progress when in rebuild mode so operators
              # can track completion percentage during long replays.
              new_state =
                if state.rebuild_total && state.rebuild_total > 0 do
                  replayed = state.rebuild_events_replayed + 1

                  :telemetry.execute(
                    [:orkestra, :projector, :rebuild_progress],
                    %{events_replayed: replayed, total_events: state.rebuild_total},
                    %{
                      projector_name: projector_name,
                      percent: Float.round(replayed / state.rebuild_total * 100, 1)
                    }
                  )

                  %{state | attempts: 0, rebuild_events_replayed: replayed}
                else
                  %{state | attempts: 0}
                end

              {:noreply, new_state}

            {:error, step, reason, _changes} ->
              # TEL-01: Mark span as error on transaction failure
              Tracer.set_status(:error, inspect(reason))

              Logger.warning("Projector event commit failed",
                projector: projector_name,
                position: position,
                step: step,
                reason: inspect(reason),
                orkestra: :projector
              )

              handle_failure(event, {step, reason}, state)
          end

        {:error, reason} ->
          # TEL-01: Mark span as error on storage adapter failure
          Tracer.set_status(:error, inspect(reason))

          Logger.warning("Projector storage_adapter.write/4 failed",
            projector: projector_name,
            position: position,
            reason: inspect(reason),
            orkestra: :projector
          )

          handle_failure(event, reason, state)
      end
    end
  end

  # Branches between live single-doc write and catch-up bulk buffer accumulation
  defp apply_es_event(event, %{action: :index, id: id, doc: doc}, position, state) do
    action = %Snap.Bulk.Action.Index{id: id, doc: doc}

    case state.es_mode do
      :live ->
        commit_es_single_doc(event, action, position, state)

      :catching_up ->
        new_buffer = state.es_buffer ++ [{position, action}]

        if length(new_buffer) >= state.es_batch_size do
          flush_es_buffer(event, new_buffer, %{state | es_buffer: []})
        else
          {:noreply, %{state | es_buffer: new_buffer}}
        end
    end
  end

  # Live mode: writes a single document immediately via Snap.Document.index/6
  defp commit_es_single_doc(event, action, position, state) do
    %{adapter_opts: adapter_opts, projector_name: projector_name} = state
    cluster = Keyword.fetch!(adapter_opts, :cluster)
    index = Keyword.fetch!(adapter_opts, :index)
    engine = Keyword.get(adapter_opts, :engine, :elasticsearch)

    result =
      Tracer.with_span "orkestra.es.single_doc_index",
        attributes:
          Map.put(
            OTel.es_span_attrs(projector_name, index, engine),
            "orkestra.projector.position",
            position
          ) do
        case Snap.Document.index(cluster, index, action.doc, action.id) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Tracer.set_status(:error, inspect(reason))
            {:error, reason}
        end
      end

    case result do
      :ok ->
        commit_es_checkpoint(event, position, state)

      {:error, reason} ->
        Logger.warning("ES single-doc index failed",
          projector: projector_name,
          position: position,
          reason: inspect(reason),
          orkestra: :projector
        )

        handle_failure(event, reason, state)
    end
  end

  # Catch-up mode: bulk-flushes the accumulated buffer via Snap.Bulk.perform/4
  defp flush_es_buffer(last_event, buffer, state) do
    %{adapter_opts: adapter_opts, projector_name: projector_name} = state
    cluster = Keyword.fetch!(adapter_opts, :cluster)
    index = Keyword.fetch!(adapter_opts, :index)
    engine = Keyword.get(adapter_opts, :engine, :elasticsearch)

    actions = Enum.map(buffer, fn {_pos, action} -> action end)
    {last_position, _} = List.last(buffer)

    started_at = System.monotonic_time(:millisecond)

    result =
      Tracer.with_span "orkestra.es.bulk_flush",
        attributes: OTel.es_span_attrs(projector_name, index, engine, length(actions)) do
        # Always pass page_size + page_wait: 0 for bounded GenServer buffers
        # to avoid the 15-second default page_wait in Snap.Bulk (T-07-05)
        case Snap.Bulk.perform(actions, cluster, index,
               page_size: length(actions),
               page_wait: 0
             ) do
          :ok ->
            :ok

          {:error, reason} ->
            Tracer.set_status(:error, inspect(reason))
            {:error, reason}
        end
      end

    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    case result do
      :ok ->
        :telemetry.execute(
          [:orkestra, :projector, :es_bulk_flush],
          %{batch_size: length(actions), duration_ms: elapsed_ms},
          %{projector_name: projector_name, index: index, engine: engine}
        )

        # Advance checkpoint to last position in the flushed batch
        state_after_flush = %{
          state
          | es_buffer: [],
            rebuild_events_replayed: state.rebuild_events_replayed + length(buffer)
        }

        commit_es_checkpoint(last_event, last_position, state_after_flush)

      {:error, %Snap.BulkError{errors: errors} = bulk_err} ->
        Logger.warning("ES bulk flush partial failure",
          projector: projector_name,
          error_count: length(errors),
          errors:
            Enum.map(errors, fn e -> %{type: e.type, message: e.message, status: e.status} end),
          orkestra: :projector
        )

        # Do NOT advance checkpoint on partial failure (T-07-01) — at-least-once replay
        handle_failure(last_event, bulk_err, %{state | es_buffer: []})

      {:error, reason} ->
        Logger.warning("ES bulk flush failed",
          projector: projector_name,
          reason: inspect(reason),
          orkestra: :projector
        )

        handle_failure(last_event, reason, %{state | es_buffer: []})
    end
  end

  # Commits the Postgres checkpoint after a successful ES write (ES-first semantics)
  defp commit_es_checkpoint(event, position, state) do
    %{repo: repo, projector_name: projector_name} = state
    now = DateTime.utc_now()

    checkpoint = %Checkpoint{
      projector_name: projector_name,
      last_position: position,
      halted: false,
      updated_at: now
    }

    checkpoint_multi =
      Ecto.Multi.new()
      |> Ecto.Multi.insert(:checkpoint, checkpoint,
        on_conflict: [set: [last_position: position, halted: false, updated_at: now]],
        conflict_target: :projector_name
      )

    # ES path: checkpoint transaction runs standalone (not via Ecto.Multi.append)
    case repo.transaction(checkpoint_multi) do
      {:ok, _} ->
        Logger.debug("ES projector checkpoint updated",
          projector: projector_name,
          position: position,
          orkestra: :projector
        )

        lag = (state.last_seen_position || position) - position

        :telemetry.execute(
          [:orkestra, :projector, :lag],
          %{lag: lag},
          %{projector_name: projector_name}
        )

        new_state =
          if state.rebuild_total && state.rebuild_total > 0 do
            replayed = state.rebuild_events_replayed

            :telemetry.execute(
              [:orkestra, :projector, :rebuild_progress],
              %{events_replayed: replayed, total_events: state.rebuild_total},
              %{
                projector_name: projector_name,
                percent: Float.round(replayed / state.rebuild_total * 100, 1)
              }
            )

            %{state | attempts: 0}
          else
            %{state | attempts: 0}
          end

        {:noreply, new_state}

      {:error, step, reason, _} ->
        Logger.warning("ES projector checkpoint commit failed",
          projector: projector_name,
          position: position,
          step: step,
          reason: inspect(reason),
          orkestra: :projector
        )

        handle_failure(event, {step, reason}, state)
    end
  end

  # Skip path: event handler returned :skip — advance checkpoint without ES write
  defp update_es_checkpoint_only(event, position, state) do
    %{projector_name: projector_name} = state

    Logger.debug("ES projector skipping event (no write needed)",
      projector: projector_name,
      position: position,
      orkestra: :projector
    )

    commit_es_checkpoint(event, position, state)
  end

  # Best-effort flush of remaining ES buffer on GenServer termination.
  # Uses synchronous Snap.Bulk.perform without OTel (process is terminating).
  # On failure, logs a warning — events will be replayed on restart (at-least-once semantics).
  defp flush_es_buffer_on_terminate(state) do
    %{adapter_opts: adapter_opts, projector_name: projector_name, es_buffer: buffer} = state
    cluster = Keyword.fetch!(adapter_opts, :cluster)
    index = Keyword.fetch!(adapter_opts, :index)

    actions = Enum.map(buffer, fn {_pos, action} -> action end)
    {last_position, _} = List.last(buffer)

    case Snap.Bulk.perform(actions, cluster, index,
           page_size: length(actions),
           page_wait: 0
         ) do
      :ok ->
        now = DateTime.utc_now()

        checkpoint = %Checkpoint{
          projector_name: projector_name,
          last_position: last_position,
          halted: false,
          updated_at: now
        }

        checkpoint_multi =
          Ecto.Multi.new()
          |> Ecto.Multi.insert(:checkpoint, checkpoint,
            on_conflict: [set: [last_position: last_position, halted: false, updated_at: now]],
            conflict_target: :projector_name
          )

        case state.repo.transaction(checkpoint_multi) do
          {:ok, _} ->
            Logger.debug("ES projector terminate flush: checkpoint updated",
              projector: projector_name,
              last_position: last_position,
              orkestra: :projector
            )

          {:error, step, reason, _} ->
            Logger.warning("ES projector terminate flush: checkpoint update failed",
              projector: projector_name,
              step: step,
              reason: inspect(reason),
              orkestra: :projector
            )
        end

      {:error, reason} ->
        Logger.warning(
          "ES projector terminate flush failed — buffered events will be replayed on restart",
          projector: projector_name,
          buffer_size: length(buffer),
          reason: inspect(reason),
          orkestra: :projector
        )
    end
  end

  # Decides whether to retry (with backoff) or park-and-halt
  defp handle_failure(event, reason, state) do
    new_attempts = state.attempts + 1

    case Lifecycle.classify(new_attempts, state.lifecycle_config) do
      :retry ->
        delay = Lifecycle.next_delay(new_attempts, state.lifecycle_config)

        Logger.warning("Projector scheduling retry",
          projector: state.projector_name,
          position: event.global_position,
          attempts: new_attempts,
          delay_ms: delay,
          orkestra: :projector
        )

        Process.send_after(self(), {:retry_event, event}, delay)

        :telemetry.execute(
          [:orkestra, :projector, :retry],
          %{attempts: new_attempts, delay_ms: delay},
          %{projector_name: state.projector_name, position: event.global_position}
        )

        {:noreply, %{state | attempts: new_attempts}}

      :park ->
        park_and_halt(event, reason, new_attempts, state)
    end
  end

  # Atomically writes the dead_letter row + halted checkpoint in one transaction,
  # then transitions the GenServer to idle halted state (no stop tuple — stays alive)
  defp park_and_halt(event, reason, attempts, state) do
    %{repo: repo, projector_name: projector_name} = state
    now = DateTime.utc_now()

    dead_letter = %DeadLetter{
      projector_name: projector_name,
      position: event.global_position,
      event_data: event,
      error: describe_reason(reason),
      attempts: attempts,
      occurred_at: now
    }

    # Keep last_position at the last committed checkpoint (or -1 when there is
    # none yet, as in :load_checkpoint) so that on a future restart the failing
    # event is NOT skipped: subscribe_from_position uses exclusive > semantics,
    # so resuming from the last committed position re-delivers the failing
    # event (PROJ-03). Never derive it arithmetically (e.g. position - 1):
    # EventStoreDB positions are $all commit positions, not contiguous
    # integers, and an invalid position makes the subscription fail.
    halt_position =
      case repo.get_by(Checkpoint, projector_name: projector_name) do
        %Checkpoint{last_position: last_position} -> last_position
        nil -> -1
      end

    halted_checkpoint = %Checkpoint{
      projector_name: projector_name,
      last_position: halt_position,
      halted: true,
      halted_at: now
    }

    halt_multi =
      Ecto.Multi.new()
      |> Ecto.Multi.insert(:dead_letter, dead_letter)
      |> Ecto.Multi.insert(:halted_checkpoint, halted_checkpoint,
        on_conflict: [
          set: [
            halted: true,
            halted_at: now,
            last_position: halt_position,
            updated_at: now
          ]
        ],
        conflict_target: :projector_name
      )

    case repo.transaction(halt_multi) do
      {:ok, _} ->
        Logger.error("Projector halted after exhausting retries",
          projector: projector_name,
          position: event.global_position,
          attempts: attempts,
          reason: describe_reason(reason),
          orkestra: :projector
        )

      {:error, step, db_reason, _} ->
        Logger.error("Projector failed to persist halt — staying halted",
          projector: projector_name,
          position: event.global_position,
          step: step,
          db_reason: inspect(db_reason),
          orkestra: :projector
        )
    end

    # TEL-04: Emit halt telemetry regardless of DB success/failure — the
    # GenServer is halting either way and operators need alerting.
    :telemetry.execute(
      [:orkestra, :projector, :halted],
      %{attempts: attempts},
      %{
        projector_name: projector_name,
        position: event.global_position,
        reason: describe_reason(reason)
      }
    )

    Tracer.add_event("projector.halted", %{
      "orkestra.projector.name" => projector_name,
      "orkestra.projector.position" => event.global_position,
      "error.attempts" => attempts
    })

    # Always transition to halted state — a DB failure persisting the halt is
    # still a severe condition; stay alive to avoid supervisor restart loops
    # (plan prohibitions; no stop tuple).
    {:noreply, %{state | halted: true, attempts: 0}}
  end

  # Renders a failure reason for logs, telemetry, and the dead-letter `error`
  # column. A rescued exception is carried as `{:projection_raised, formatted}`
  # where `formatted` already holds the exception message + stacktrace
  # (`Exception.format/3`), so it is used verbatim; every other reason is
  # inspected exactly as before (unchanged for value-errors).
  defp describe_reason({:projection_raised, formatted}) when is_binary(formatted), do: formatted
  defp describe_reason(reason), do: inspect(reason)
end
