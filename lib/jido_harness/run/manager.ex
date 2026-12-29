defmodule Jido.Harness.RunManager do
  @moduledoc false

  alias Jido.Harness.{Await, CursorStream, Error, ID, Registry, RunInfo, RunWorker}
  alias Jido.Harness.ReplayStore
  alias Jido.Harness.Run.ACP
  alias Jido.Harness.Session.RequestValidator
  alias Jido.Harness.SessionManager
  alias Jido.Harness.Validation

  @max_replay_limit 10_000

  @doc "Validates a resolved request and starts its worker under the run supervisor."
  def start(provider, request) do
    with {:ok, adapter} <- Registry.lookup(provider),
         {:ok, spec} <- Registry.spec(provider),
         {:ok, acp_agent} <- require_acp_agent(spec),
         request = %{request | provider: spec.provider},
         {:ok, session_request, turn_request} <- ACP.prepare(request, spec, acp_agent),
         :ok <- SessionManager.validate_request(session_request, spec, acp_agent),
         :ok <- SessionManager.validate_adapter_request(adapter, session_request),
         :ok <-
           RequestValidator.validate_turn_request(
             %{provider: provider, adapter: adapter, acp_agent: acp_agent, request: session_request},
             turn_request
           ) do
      id = ID.generate("run")
      config = Registry.provider_config(provider)

      case DynamicSupervisor.start_child(
             Jido.Harness.RunSupervisor,
             {RunWorker, {id, provider, request, adapter, acp_agent, session_request, turn_request, config}}
           ) do
        {:ok, _pid} ->
          {:ok, id}

        {:error, reason} ->
          {:error,
           Error.execution("could not start harness run",
             provider: provider,
             details: %{reason: inspect(reason)}
           )}
      end
    end
  end

  defp require_acp_agent(%{acp_agent: %Jido.Harness.ACPAgentSpec{} = acp_agent}), do: {:ok, acp_agent}

  defp require_acp_agent(spec) do
    {:error, Error.validation("provider does not expose an ACP agent", provider: spec.provider)}
  end

  @doc "Reads the current information from a registered run worker."
  def info(id), do: call(id, :info)

  @doc "Lists registered runs, optionally filtered by provider or state."
  def list(filters \\ []) do
    providers = Keyword.get(filters, :providers)
    states = Keyword.get(filters, :states)

    Jido.Harness.RunRegistry
    |> Elixir.Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.flat_map(fn id ->
      case info(id) do
        {:ok, info} -> [info]
        _ -> []
      end
    end)
    |> Enum.filter(fn info ->
      (is_nil(providers) or info.provider in providers) and (is_nil(states) or info.state in states)
    end)
  end

  @doc "Validates the cursor and limit before requesting retained run Signals."
  def replay(id, options \\ []) do
    with {:ok, options} <- Validation.keyword_options(options),
         cursor = Keyword.get(options, :cursor, 0),
         limit = Keyword.get(options, :limit, 100),
         :ok <- validate_replay(cursor, limit) do
      call(id, {:replay, cursor, limit})
    end
  end

  @doc "Returns an explicit replay page with bounded bytes and missing ranges."
  def replay_page(id, options \\ []) do
    with {:ok, cursor, limits} <- ReplayStore.page_options(options) do
      call(id, {:replay_page, cursor, limits})
    end
  end

  @doc "Builds a cursor stream for an existing run."
  def stream(id, options \\ []) do
    with {:ok, options} <- Validation.keyword_options(options),
         {:ok, _info} <- info(id) do
      {:ok, CursorStream.build(&replay(id, cursor: &1, limit: &2), fn -> info(id) end, &RunInfo.terminal?/1, options)}
    end
  end

  @doc "Waits for a run result without cancelling the run when the wait expires."
  def await(id, timeout \\ :infinity) do
    with :ok <- Validation.await_timeout(timeout) do
      case call(id, :result) do
        {:ok, result} -> {:ok, result}
        {:pending, _info} when timeout == 0 -> {:error, :timeout}
        {:pending, _info} -> Await.call(Jido.Harness.RunRegistry, id, &{:await, &1}, timeout)
        error -> error
      end
    end
  end

  @doc "Requests cancellation from the registered run worker."
  def cancel(id), do: call(id, :cancel)
  @doc "Requests removal of a terminal run and its retained data."
  def prune(id), do: call(id, :prune)

  defp call(id, message) do
    case Elixir.Registry.lookup(Jido.Harness.RunRegistry, id) do
      [{pid, _value}] ->
        try do
          GenServer.call(pid, message, :infinity)
        catch
          :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> {:error, :not_found}
        end

      [] ->
        {:error, :not_found}
    end
  end

  defp validate_replay(cursor, limit)
       when is_integer(cursor) and cursor >= 0 and is_integer(limit) and limit > 0 and limit <= @max_replay_limit,
       do: :ok

  defp validate_replay(cursor, limit) do
    {:error,
     Error.validation("invalid replay cursor or limit",
       details: %{cursor: cursor, limit: limit, max_limit: @max_replay_limit}
     )}
  end
end
