# Plumbline requires Elixir 1.20. Older test lanes do not load it, so these
# contracts compile to nothing there and run only where Plumbline is available.
unless Code.ensure_loaded?(Plumbline.APICase) do
  defmodule Plumbline.APICase do
    @moduledoc false
    defmacro __using__(_opts), do: quote(do: import(Plumbline.APICase))
    defmacro public_api(_module, _block), do: nil
    defmacro internal(_module), do: nil
  end
end

defmodule Jido.Harness.PublicAPITest do
  use Plumbline.APICase, async: true

  public_api Jido.Harness do
    @function install: 1
    @spec default_provider() :: nil | provider()
    @spec install(provider(), keyword()) :: result(term())
    @spec providers() :: [Jido.Harness.AdapterSpec.t()]
    @spec run(provider() | request(), keyword() | request()) :: result(Jido.Harness.RunResult.t())
    @spec run(provider(), request(), keyword()) :: result(Jido.Harness.RunResult.t())
    @spec run(request()) :: result(Jido.Harness.RunResult.t())
    @spec status(provider()) :: result(Jido.Harness.ProviderStatus.t())
    @spec version() :: String.t()
    @type provider() :: atom()
    @type request() :: Jido.Harness.RunRequest.t() | String.t() | keyword() | map()
    @type result(value) :: {:error, term()} | {:ok, value}
  end

  public_api Jido.Harness.ACPAgentSpec do
    @function adapter: 2
    @function native: 2
    @spec adapter(String.t(), String.t(), keyword() | map()) :: t()
    @spec native(String.t(), [String.t()], keyword() | map()) :: t()
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct argv: :optional,
            attachment_link_name: :optional,
            auth_method: :optional,
            capabilities: :optional,
            configuration_options: :optional,
            env: :optional,
            executable: :required,
            maturity: :optional,
            package: :optional,
            session_options: :optional,
            session_provider_options: :optional,
            source: :required,
            turn_options: :optional,
            turn_provider_options: :optional
    @type t() :: %Jido.Harness.ACPAgentSpec{
            argv: [binary()],
            attachment_link_name: :basename | :uri,
            auth_method: binary() | nil | nil,
            capabilities: %Jido.Harness.SessionCapabilities{
              approvals: boolean(),
              dynamic_configuration: boolean(),
              dynamic_model: boolean(),
              follow_up: boolean(),
              interrupt: boolean(),
              load_session: boolean(),
              mcp: boolean(),
              multimodal: boolean(),
              steer: boolean(),
              structured_output: boolean(),
              usage: boolean()
            },
            configuration_options: [atom()],
            env: %{optional(binary()) => any()},
            executable: binary(),
            maturity: :experimental | :stable,
            package: binary() | nil | nil,
            session_options: :adapter | [atom()],
            session_provider_options: :adapter | [atom()],
            source: :adapter | :native,
            turn_options: :adapter | [atom()],
            turn_provider_options: :adapter | [atom()]
          }
  end

  public_api Jido.Harness.Adapter do
    @callback acp_configuration(map()) :: map()
    @callback acp_env(Jido.Harness.SessionRequest.t(), map()) :: {:error, term()} | {:ok, map()}
    @callback acp_validate_capabilities(Jido.Harness.SessionRequest.t(), map()) ::
                :ok | {:error, term()}
    @callback acp_validate_request(Jido.Harness.SessionRequest.t()) :: :ok | {:error, term()}
    @callback install(map(), keyword()) :: {:error, term()} | {:ok, map()}
    @callback spec() :: Jido.Harness.AdapterSpec.t()
    @callback status(map()) :: {:error, term()} | {:ok, Jido.Harness.ProviderStatus.t()}
    @optional_callbacks acp_configuration: 1
    @optional_callbacks acp_env: 2
    @optional_callbacks acp_validate_capabilities: 2
    @optional_callbacks acp_validate_request: 1
    @optional_callbacks install: 2
    @type context() :: %{
            :run_id => String.t(),
            :provider => atom(),
            :config => map(),
            :telemetry_context => map(),
            :process_manager => module(),
            optional(:run_owner) => pid()
          }
  end

  public_api Jido.Harness.AdapterSpec do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct acp_agent: :optional,
            capabilities: :optional,
            docs_url: :optional,
            executable: :required,
            install: :optional,
            name: :required,
            normalized_options: :optional,
            normalized_values: :optional,
            provider: :required,
            provider_options: :optional,
            request_defaults: :optional
    @type t() :: %Jido.Harness.AdapterSpec{
            acp_agent:
              %Jido.Harness.ACPAgentSpec{
                argv: [binary()],
                attachment_link_name: :basename | :uri,
                auth_method: binary() | nil | nil,
                capabilities: %Jido.Harness.SessionCapabilities{
                  approvals: boolean(),
                  dynamic_configuration: boolean(),
                  dynamic_model: boolean(),
                  follow_up: boolean(),
                  interrupt: boolean(),
                  load_session: boolean(),
                  mcp: boolean(),
                  multimodal: boolean(),
                  steer: boolean(),
                  structured_output: boolean(),
                  usage: boolean()
                },
                configuration_options: [atom()],
                env: %{optional(binary()) => any()},
                executable: binary(),
                maturity: :experimental | :stable,
                package: binary() | nil | nil,
                session_options: :adapter | [atom()],
                session_provider_options: :adapter | [atom()],
                source: :adapter | :native,
                turn_options: :adapter | [atom()],
                turn_provider_options: :adapter | [atom()]
              }
              | nil
              | nil,
            capabilities: %Jido.Harness.Capabilities{
              file_changes?: boolean(),
              native_cancel?: boolean(),
              resume?: boolean(),
              streaming?: boolean(),
              structured_output?: boolean(),
              thinking?: boolean(),
              tool_calls?: boolean(),
              tool_results?: boolean(),
              usage?: boolean()
            },
            docs_url: binary() | nil | nil,
            executable: binary(),
            install: map() | nil | nil,
            name: binary(),
            normalized_options: [atom()],
            normalized_values: %{optional(atom()) => [any()]},
            provider: atom(),
            provider_options: [atom()],
            request_defaults: map()
          }
  end

  public_api Jido.Harness.Adapters.Amp do
  end

  public_api Jido.Harness.Adapters.Antigravity do
  end

  public_api Jido.Harness.Adapters.AntigravityNative do
  end

  public_api Jido.Harness.Adapters.Claude do
  end

  public_api Jido.Harness.Adapters.Codex do
  end

  public_api Jido.Harness.Adapters.Cursor do
  end

  public_api Jido.Harness.Adapters.Gemini do
  end

  public_api Jido.Harness.Adapters.Grok do
  end

  public_api Jido.Harness.Adapters.Kimi do
  end

  public_api Jido.Harness.Adapters.Omp do
  end

  public_api Jido.Harness.Adapters.OpenCode do
  end

  public_api Jido.Harness.Adapters.Pi do
  end

  public_api Jido.Harness.Adapters.Zai do
  end

  public_api Jido.Harness.Amp do
    @function archive_thread: 1
    @function continue_orb: 2
    @function delete_thread: 1
    @function export_thread: 1
    @function list_threads: 0
    @function start_orb: 1
    @function unarchive_thread: 1
    @spec archive_thread(String.t(), keyword()) :: :ok | {:error, term()}
    @spec continue_orb(String.t(), String.t(), keyword()) ::
            Jido.Harness.result(Jido.Harness.Amp.Orb.t())
    @spec delete_thread(String.t(), keyword()) :: :ok | {:error, term()}
    @spec export_thread(String.t(), keyword()) :: Jido.Harness.result(map())
    @spec list_threads(keyword()) :: Jido.Harness.result([map()])
    @spec start_orb(String.t(), keyword()) :: Jido.Harness.result(Jido.Harness.Amp.Orb.t())
    @spec status() :: Jido.Harness.result(Jido.Harness.Amp.Status.t())
    @spec unarchive_thread(String.t(), keyword()) :: :ok | {:error, term()}
  end

  public_api Jido.Harness.Amp.Orb do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct thread_id: :required, url: :required
    @type t() :: %Jido.Harness.Amp.Orb{thread_id: binary(), url: binary()}
  end

  public_api Jido.Harness.Amp.OrbRequest do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct attachments: :optional,
            features: :optional,
            labels: :optional,
            mode: :optional,
            orb_provider: :optional,
            orb_size: :optional,
            profile: :optional,
            project: :optional,
            prompt: :required,
            title: :optional,
            visibility: :optional
    @type t() :: %Jido.Harness.Amp.OrbRequest{
            attachments: [binary()],
            features: [binary()],
            labels: [binary()],
            mode: binary() | nil | nil,
            orb_provider: binary() | nil | nil,
            orb_size: binary() | nil | nil,
            profile: binary() | nil | nil,
            project: binary() | nil | nil,
            prompt: binary(),
            title: binary() | nil | nil,
            visibility: :group | :private | :unlisted | :workspace | nil | nil
          }
  end

  public_api Jido.Harness.Amp.Status do
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct authenticated: :required,
            executable: :optional,
            features: :optional,
            installed: :required,
            labels: :optional,
            mode: :optional,
            orb_provider: :optional,
            orb_size: :optional,
            profile: :optional,
            project: :optional,
            ready: :required,
            service_url: :required,
            visibility: :optional
    @type t() :: %Jido.Harness.Amp.Status{
            authenticated: boolean(),
            executable: binary() | nil | nil,
            features: [binary()],
            installed: boolean(),
            labels: [binary()],
            mode: binary() | nil | nil,
            orb_provider: binary() | nil | nil,
            orb_size: binary() | nil | nil,
            profile: binary() | nil | nil,
            project: binary() | nil | nil,
            ready: boolean(),
            service_url: binary(),
            visibility: :group | :private | :unlisted | :workspace | nil | nil
          }
  end

  public_api Jido.Harness.ApprovalResponse do
    @spec new!(:approve | :deny | keyword() | map()) :: t()
    @spec new(:approve | :deny | keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct decision: :required, provider_options: :optional, reason: :optional, scope: :optional
    @type t() :: %Jido.Harness.ApprovalResponse{
            decision: :approve | :deny,
            provider_options: %{optional(atom() | binary()) => any()},
            reason: binary() | nil | nil,
            scope: :once | :session
          }
  end

  public_api Jido.Harness.Capabilities do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct file_changes?: :optional,
            native_cancel?: :optional,
            resume?: :optional,
            streaming?: :optional,
            structured_output?: :optional,
            thinking?: :optional,
            tool_calls?: :optional,
            tool_results?: :optional,
            usage?: :optional
    @type t() :: %Jido.Harness.Capabilities{
            file_changes?: boolean(),
            native_cancel?: boolean(),
            resume?: boolean(),
            streaming?: boolean(),
            structured_output?: boolean(),
            thinking?: boolean(),
            tool_calls?: boolean(),
            tool_results?: boolean(),
            usage?: boolean()
          }
  end

  public_api Jido.Harness.Error do
    @function execution: 1
    @function new: 2
    @function validation: 1
    @spec execution(String.t(), keyword() | map()) :: t()
    @spec new(category(), String.t(), keyword() | map()) :: t()
    @spec schema() :: Zoi.schema()
    @spec validation(String.t(), keyword() | map()) :: t()
    @struct __exception__: :optional,
            category: :optional,
            cause: :optional,
            details: :optional,
            message: :optional,
            provider: :optional,
            run_id: :optional
    @type category() ::
            :cancelled
            | :configuration
            | :execution
            | :internal
            | :process
            | :provider
            | :timeout
            | :validation
    @type t() :: %Jido.Harness.Error{
            __exception__: term(),
            category:
              :cancelled
              | :configuration
              | :execution
              | :internal
              | :process
              | :provider
              | :timeout
              | :validation,
            cause: any() | nil | nil,
            details: map(),
            message: binary(),
            provider: atom() | nil | nil,
            run_id: binary() | nil | nil
          }
  end

  public_api Jido.Harness.Escript do
    @function bootstrap_erlexec: 0
    @function bootstrap_native: 0
    @spec bootstrap_erlexec(keyword()) :: {:error, Jido.Harness.Error.t()} | {:ok, String.t()}
    @spec bootstrap_native(keyword()) :: {:error, Jido.Harness.Error.t()} | {:ok, String.t()}
  end

  public_api Jido.Harness.IntegrationCase do
    @macro harness_contract_tests: 0
  end

  public_api Jido.Harness.Process do
    @function await: 1
    @function list: 0
    @function replay: 1
    @function replay_page: 1
    @function stream: 1
    @function unsafe_shell_spec: 1
    @spec await(String.t(), timeout()) :: Jido.Harness.result(Jido.Harness.ProcessInfo.t())
    @spec cancel(String.t()) :: :ok | {:error, term()}
    @spec close_input(String.t()) :: :ok | {:error, term()}
    @spec info(String.t()) :: Jido.Harness.result(Jido.Harness.ProcessInfo.t())
    @spec kill(String.t()) :: :ok | {:error, term()}
    @spec list(keyword()) :: [Jido.Harness.ProcessInfo.t()]
    @spec prune(String.t()) :: :ok | {:error, term()}
    @spec replay(String.t(), keyword()) :: Jido.Harness.result([Jido.Signal.t()])
    @spec replay_page(String.t(), keyword()) :: Jido.Harness.result(Jido.Harness.ReplayStore.Page.t())
    @spec send_input(String.t(), binary()) :: :ok | {:error, term()}
    @spec start(Jido.Harness.ProcessSpec.t() | keyword() | map()) :: Jido.Harness.result(String.t())
    @spec stream(String.t(), keyword()) :: Jido.Harness.result(term())
    @spec unsafe_shell_spec(String.t(), keyword()) ::
            Jido.Harness.result(Jido.Harness.ProcessSpec.t())
  end

  public_api Jido.Harness.ProcessInfo do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @spec terminal?(t()) :: boolean()
    @struct error: :optional,
            exit_status: :optional,
            finished_at: :optional,
            journal_dir: :optional,
            metadata: :optional,
            os_pid: :optional,
            output_cursor: :optional,
            process_id: :required,
            replay_store: :optional,
            started_at: :required,
            state: :required
    @type state() :: :cancelled | :exited | :failed | :running | :starting | :stopping | :timed_out
    @type t() :: %Jido.Harness.ProcessInfo{
            error: any() | nil | nil,
            exit_status: integer() | nil | nil,
            finished_at: binary() | nil | nil,
            journal_dir: binary() | nil | nil,
            metadata: map(),
            os_pid: integer() | nil | nil,
            output_cursor: integer(),
            process_id: binary(),
            replay_store: map(),
            started_at: binary(),
            state: :cancelled | :exited | :failed | :running | :starting | :stopping | :timed_out
          }
  end

  public_api Jido.Harness.ProcessSpec do
    @spec new!(keyword() | map() | t()) :: t()
    @spec new(keyword() | map() | t()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec resolve_executable(String.t()) :: {:error, Jido.Harness.Error.t()} | {:ok, String.t()}
    @spec schema() :: Zoi.schema()
    @struct argv: :optional,
            cwd: :optional,
            env: :optional,
            env_mode: :optional,
            executable: :required,
            idle_timeout_ms: :optional,
            lifecycle_owner: :optional,
            metadata: :optional,
            pty: :optional,
            retention: :optional,
            runtime_timeout_ms: :optional,
            startup_timeout_ms: :optional,
            stdin: :optional
    @type t() :: %Jido.Harness.ProcessSpec{
            argv: [binary()],
            cwd: binary() | nil | nil,
            env: %{optional(binary()) => any()},
            env_mode: :overlay | :replace,
            executable: binary(),
            idle_timeout_ms: :infinity | integer(),
            lifecycle_owner: nil | nil | pid(),
            metadata: map(),
            pty: any(),
            retention: map(),
            runtime_timeout_ms: :infinity | integer(),
            startup_timeout_ms: integer(),
            stdin: boolean()
          }
  end

  public_api Jido.Harness.ProviderStatus do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec ready?(t()) :: boolean()
    @spec schema() :: Zoi.schema()
    @struct acp_agent: :optional,
            authenticated: :optional,
            capabilities: :optional,
            compatible: :optional,
            details: :optional,
            error: :optional,
            executable: :optional,
            installed: :optional,
            provider: :required,
            session_ready: :optional,
            smoke_ready: :optional,
            version: :optional
    @type t() :: %Jido.Harness.ProviderStatus{
            acp_agent:
              %Jido.Harness.ACPAgentSpec{
                argv: [binary()],
                attachment_link_name: :basename | :uri,
                auth_method: binary() | nil | nil,
                capabilities: %Jido.Harness.SessionCapabilities{
                  approvals: boolean(),
                  dynamic_configuration: boolean(),
                  dynamic_model: boolean(),
                  follow_up: boolean(),
                  interrupt: boolean(),
                  load_session: boolean(),
                  mcp: boolean(),
                  multimodal: boolean(),
                  steer: boolean(),
                  structured_output: boolean(),
                  usage: boolean()
                },
                configuration_options: [atom()],
                env: %{optional(binary()) => any()},
                executable: binary(),
                maturity: :experimental | :stable,
                package: binary() | nil | nil,
                session_options: :adapter | [atom()],
                session_provider_options: :adapter | [atom()],
                source: :adapter | :native,
                turn_options: :adapter | [atom()],
                turn_provider_options: :adapter | [atom()]
              }
              | nil
              | nil,
            authenticated: :unknown | boolean(),
            capabilities: %Jido.Harness.Capabilities{
              file_changes?: boolean(),
              native_cancel?: boolean(),
              resume?: boolean(),
              streaming?: boolean(),
              structured_output?: boolean(),
              thinking?: boolean(),
              tool_calls?: boolean(),
              tool_results?: boolean(),
              usage?: boolean()
            },
            compatible: boolean(),
            details: map(),
            error: any() | nil | nil,
            executable: binary() | nil | nil,
            installed: boolean(),
            provider: atom(),
            session_ready: boolean() | nil | nil,
            smoke_ready: boolean(),
            version: binary() | nil | nil
          }
  end

  public_api Jido.Harness.Registry do
    @spec default_provider() :: atom() | nil
    @spec lookup(atom()) :: {:error, Jido.Harness.Error.t()} | {:ok, module()}
    @spec provider_config(atom()) :: map()
    @spec providers() :: %{optional(atom()) => module()}
    @spec spec(atom()) :: {:error, term()} | {:ok, Jido.Harness.AdapterSpec.t()}
  end

  public_api Jido.Harness.ReplayStore do
    @callback append(term(), replay_record()) :: {:error, term(), term()} | {:ok, term()}
    @callback close(term()) :: :ok | {:error, term()}
    @callback delete(term()) :: :ok | {:error, term()}
    @callback info(term()) :: info()
    @callback open(resource(), map()) :: {:error, term()} | {:ok, term()}
    @callback read(term(), non_neg_integer(), limits()) ::
                {:error, term(), term()} | {:ok, Jido.Harness.ReplayStore.Page.t(), term()}
    @callback validate_options(map()) :: :ok | {:error, term()}
    @spec validate_read(term(), term(), term()) :: :ok | {:error, :invalid_replay_limits}
    @type info() :: %{
            optional(:directory) => String.t() | nil,
            oldest_sequence: nil | pos_integer(),
            latest_sequence: non_neg_integer(),
            retained_bytes: non_neg_integer(),
            retained_signals: non_neg_integer()
          }
    @type limits() :: %{max_signals: pos_integer(), max_bytes: pos_integer()}
    @type replay_record() :: %{required(String.t()) => term()}
    @type resource() :: %{kind: :process | :run | :session, id: String.t(), format_version: 2}
  end

  public_api Jido.Harness.ReplayStore.ETS do
  end

  public_api Jido.Harness.ReplayStore.File do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, term()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct journal: :required, latest: :optional
    @type t() :: %Jido.Harness.ReplayStore.File{journal: any(), latest: integer()}
  end

  public_api Jido.Harness.ReplayStore.Memory do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, term()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct backend: :optional,
            bytes: :optional,
            count: :optional,
            data: :required,
            latest: :optional,
            max_bytes: :optional,
            max_signals: :optional
    @type t() :: %Jido.Harness.ReplayStore.Memory{
            backend: atom(),
            bytes: integer(),
            count: integer(),
            data: any(),
            latest: integer(),
            max_bytes: integer(),
            max_signals: integer()
          }
  end

  public_api Jido.Harness.ReplayStore.Page do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, term()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct bytes: :optional,
            gaps: :optional,
            latest_sequence: :optional,
            next_cursor: :optional,
            oldest_sequence: :optional,
            records: :optional
    @type t() :: %Jido.Harness.ReplayStore.Page{
            bytes: integer(),
            gaps: [any()],
            latest_sequence: integer(),
            next_cursor: integer(),
            oldest_sequence: integer() | nil | nil,
            records: [any()]
          }
  end

  public_api Jido.Harness.Run do
    @function await: 1
    @function list: 0
    @function replay: 1
    @function replay_page: 1
    @function stream: 1
    @spec await(String.t(), timeout()) :: Jido.Harness.result(Jido.Harness.RunResult.t())
    @spec cancel(String.t()) :: :ok | {:error, term()}
    @spec info(String.t()) :: Jido.Harness.result(Jido.Harness.RunInfo.t())
    @spec list(keyword()) :: [Jido.Harness.RunInfo.t()]
    @spec prune(String.t()) :: :ok | {:error, term()}
    @spec replay(String.t(), keyword()) :: Jido.Harness.result([Jido.Signal.t()])
    @spec replay_page(String.t(), keyword()) :: Jido.Harness.result(Jido.Harness.ReplayStore.Page.t())
    @spec start(Jido.Harness.provider() | Jido.Harness.request(), Jido.Harness.request() | keyword()) ::
            Jido.Harness.result(String.t())
    @spec start(Jido.Harness.provider(), Jido.Harness.request(), keyword()) ::
            Jido.Harness.result(String.t())
    @spec start(Jido.Harness.request()) :: Jido.Harness.result(String.t())
    @spec stream(String.t(), keyword()) :: Jido.Harness.result(term())
  end

  public_api Jido.Harness.RunInfo do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @spec terminal?(t()) :: boolean()
    @struct error: :optional,
            finished_at: :optional,
            journal_dir: :optional,
            metadata: :optional,
            output_cursor: :optional,
            provider: :required,
            provider_session_id: :optional,
            replay_store: :optional,
            run_id: :required,
            started_at: :required,
            state: :required
    @type state() :: :cancelled | :completed | :failed | :running | :starting
    @type t() :: %Jido.Harness.RunInfo{
            error: any() | nil | nil,
            finished_at: binary() | nil | nil,
            journal_dir: binary() | nil | nil,
            metadata: map(),
            output_cursor: integer(),
            provider: atom(),
            provider_session_id: binary() | nil | nil,
            replay_store: map(),
            run_id: binary(),
            started_at: binary(),
            state: :cancelled | :completed | :failed | :running | :starting
          }
  end

  public_api Jido.Harness.RunRequest do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct acp_path: :optional,
            add_dirs: :optional,
            allowed_tools: :optional,
            approval_mode: :optional,
            approval_timeout_ms: :optional,
            attachments: :optional,
            cwd: :required,
            disallowed_tools: :optional,
            env: :optional,
            env_mode: :optional,
            idle_timeout_ms: :optional,
            max_turns: :optional,
            mcp_config: :optional,
            metadata: :optional,
            model: :optional,
            prompt: :required,
            provider: :optional,
            provider_options: :optional,
            provider_session_id: :optional,
            reasoning_effort: :optional,
            runtime_timeout_ms: :optional,
            sandbox_mode: :optional,
            structured_output: :optional,
            system_prompt: :optional
    @type t() :: %Jido.Harness.RunRequest{
            acp_path: binary() | nil | nil,
            add_dirs: [binary()] | nil | nil,
            allowed_tools: [binary()] | nil | nil,
            approval_mode: :auto_approve | :auto_edit | :default | :prompt,
            approval_timeout_ms: :infinity | integer(),
            attachments: [binary()],
            cwd: binary(),
            disallowed_tools: [binary()] | nil | nil,
            env: %{optional(binary()) => any()},
            env_mode: :overlay | :replace,
            idle_timeout_ms: :infinity | integer(),
            max_turns: integer() | nil | nil,
            mcp_config: any() | nil | nil,
            metadata: %{optional(atom() | binary()) => any()},
            model: binary() | nil | nil,
            prompt: binary(),
            provider: atom() | nil | nil,
            provider_options: %{optional(atom() | binary()) => any()},
            provider_session_id: binary() | nil | nil,
            reasoning_effort: :auto | :high | :low | :max | :medium | :off | :xhigh | nil | nil,
            runtime_timeout_ms: :infinity | integer(),
            sandbox_mode: :default | :read_only | :unrestricted | :workspace_write,
            structured_output:
              %Jido.Harness.StructuredOutput{
                isolation: :ephemeral_read_only,
                max_output_bytes: integer(),
                schema: map(),
                schema_id: binary()
              }
              | nil
              | nil,
            system_prompt: binary() | nil | nil
          }
  end

  public_api Jido.Harness.RunResult do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct error: :optional,
            metadata: :optional,
            provider: :required,
            provider_session_id: :optional,
            run_id: :required,
            signals: :optional,
            status: :required,
            structured_output: :optional,
            text: :optional,
            text_truncated?: :optional,
            usage: :optional
    @type t() :: %Jido.Harness.RunResult{
            error: any() | nil | nil,
            metadata: map(),
            provider: atom(),
            provider_session_id: binary() | nil | nil,
            run_id: binary(),
            signals: [
              %Jido.Signal{
                data: term(),
                data_base64?: term(),
                data_present?: term(),
                datacontenttype: term(),
                dataschema: term(),
                extensions: term(),
                id: term(),
                source: term(),
                specversion: term(),
                subject: term(),
                time: term(),
                type: term()
              }
            ],
            status: :cancelled | :completed | :failed,
            structured_output: map() | nil | nil,
            text: binary(),
            text_truncated?: boolean(),
            usage: map()
          }
  end

  public_api Jido.Harness.Session do
    @function await: 2
    @function follow_up: 2
    @function interrupt: 1
    @function list: 0
    @function replay: 1
    @function replay_page: 1
    @function send_message: 2
    @function start: 1
    @function start: 2
    @function steer: 2
    @function stream: 1
    @spec await(String.t(), String.t(), timeout()) :: Jido.Harness.result(Jido.Harness.TurnResult.t())
    @spec close(String.t()) :: :ok | {:error, term()}
    @spec configure(String.t(), map()) :: :ok | {:error, term()}
    @spec follow_up(String.t(), turn_input(), keyword()) :: Jido.Harness.result(String.t())
    @spec info(String.t()) :: Jido.Harness.result(Jido.Harness.SessionInfo.t())
    @spec interrupt(String.t(), :active | String.t()) :: :ok | {:error, term()}
    @spec kill(String.t()) :: :ok | {:error, term()}
    @spec list(keyword()) :: [Jido.Harness.SessionInfo.t()]
    @spec prune(String.t()) :: :ok | {:error, term()}
    @spec replay(String.t(), keyword()) :: Jido.Harness.result([Jido.Signal.t()])
    @spec replay_page(String.t(), keyword()) :: Jido.Harness.result(Jido.Harness.ReplayStore.Page.t())
    @spec respond_approval(String.t(), String.t(), term()) :: :ok | {:error, term()}
    @spec send_message(String.t(), turn_input(), keyword()) :: Jido.Harness.result(String.t())
    @spec start(Jido.Harness.provider(), request(), keyword()) :: Jido.Harness.result(String.t())
    @spec steer(String.t(), turn_input(), keyword()) :: Jido.Harness.result(String.t())
    @spec stream(String.t(), keyword()) :: Jido.Harness.result(term())
    @type request() :: Jido.Harness.SessionRequest.t() | keyword() | map()
    @type turn_input() :: Jido.Harness.TurnRequest.t() | String.t() | keyword() | map()
  end

  public_api Jido.Harness.SessionAdapter do
    @callback close(handle()) :: :ok | {:error, term()}
    @callback configure(handle(), map()) :: :ok | {:error, term()}
    @callback interrupt(handle(), :active | String.t()) :: :ok | {:error, term()}
    @callback open(Jido.Harness.SessionRequest.t(), context()) :: {:error, term()} | {:ok, handle()}
    @callback respond_approval(handle(), String.t(), Jido.Harness.ApprovalResponse.t()) ::
                :ok | {:error, term()}
    @callback send(handle(), Jido.Harness.TurnRequest.t(), String.t()) :: :ok | {:error, term()}
    @callback steer(handle(), Jido.Harness.TurnRequest.t(), String.t()) :: :ok | {:error, term()}
    @optional_callbacks configure: 2
    @optional_callbacks respond_approval: 3
    @optional_callbacks steer: 3
    @type context() :: %{
            session_id: String.t(),
            provider: atom(),
            owner: pid(),
            adapter: module(),
            config: map(),
            process_manager: module(),
            telemetry_context: map()
          }
    @type handle() :: pid() | term()
  end

  public_api Jido.Harness.SessionCapabilities do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @spec supported?(t(), atom()) :: boolean()
    @struct approvals: :optional,
            dynamic_configuration: :optional,
            dynamic_model: :optional,
            follow_up: :optional,
            interrupt: :optional,
            load_session: :optional,
            mcp: :optional,
            multimodal: :optional,
            steer: :optional,
            structured_output: :optional,
            usage: :optional
    @type t() :: %Jido.Harness.SessionCapabilities{
            approvals: boolean(),
            dynamic_configuration: boolean(),
            dynamic_model: boolean(),
            follow_up: boolean(),
            interrupt: boolean(),
            load_session: boolean(),
            mcp: boolean(),
            multimodal: boolean(),
            steer: boolean(),
            structured_output: boolean(),
            usage: boolean()
          }
  end

  public_api Jido.Harness.SessionInfo do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @spec terminal?(t()) :: boolean()
    @struct active_turn_id: :optional,
            error: :optional,
            finished_at: :optional,
            journal_dir: :optional,
            metadata: :optional,
            output_cursor: :optional,
            pending_approvals: :optional,
            provider: :required,
            provider_session_id: :optional,
            queued_turns: :optional,
            replay_store: :optional,
            session_id: :required,
            started_at: :required,
            state: :required
    @type state() ::
            :awaiting_approval
            | :cancelled
            | :closed
            | :closing
            | :failed
            | :idle
            | :running
            | :starting
    @type t() :: %Jido.Harness.SessionInfo{
            active_turn_id: binary() | nil | nil,
            error: any() | nil | nil,
            finished_at: binary() | nil | nil,
            journal_dir: binary() | nil | nil,
            metadata: map(),
            output_cursor: integer(),
            pending_approvals: integer(),
            provider: atom(),
            provider_session_id: binary() | nil | nil,
            queued_turns: integer(),
            replay_store: map(),
            session_id: binary(),
            started_at: binary(),
            state:
              :awaiting_approval
              | :cancelled
              | :closed
              | :closing
              | :failed
              | :idle
              | :running
              | :starting
          }
  end

  public_api Jido.Harness.SessionRequest do
    @spec new!(keyword() | map()) :: t()
    @spec new(term()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct acp_path: :optional,
            add_dirs: :optional,
            allowed_tools: :optional,
            approval_mode: :optional,
            approval_timeout_ms: :optional,
            cwd: :required,
            disallowed_tools: :optional,
            env: :optional,
            env_mode: :optional,
            fork_session_id: :optional,
            max_pending_approvals: :optional,
            max_queued_bytes: :optional,
            max_queued_turns: :optional,
            max_result_bytes: :optional,
            max_retained_turns: :optional,
            mcp_config: :optional,
            metadata: :optional,
            model: :optional,
            provider: :optional,
            provider_options: :optional,
            provider_session_id: :optional,
            reasoning_effort: :optional,
            retention: :optional,
            sandbox_mode: :optional,
            session_idle_timeout_ms: :optional,
            system_prompt: :optional,
            turn_idle_timeout_ms: :optional,
            turn_runtime_timeout_ms: :optional
    @type t() :: %Jido.Harness.SessionRequest{
            acp_path: binary() | nil | nil,
            add_dirs: [binary()] | nil | nil,
            allowed_tools: [binary()] | nil | nil,
            approval_mode: :auto_approve | :auto_edit | :default | :prompt,
            approval_timeout_ms: :infinity | integer(),
            cwd: binary(),
            disallowed_tools: [binary()] | nil | nil,
            env: %{optional(binary()) => any()},
            env_mode: :overlay | :replace,
            fork_session_id: binary() | nil | nil,
            max_pending_approvals: integer(),
            max_queued_bytes: integer(),
            max_queued_turns: integer(),
            max_result_bytes: integer(),
            max_retained_turns: integer(),
            mcp_config: any() | nil | nil,
            metadata: %{optional(atom() | binary()) => any()},
            model: binary() | nil | nil,
            provider: atom() | nil | nil,
            provider_options: %{optional(atom() | binary()) => any()},
            provider_session_id: binary() | nil | nil,
            reasoning_effort: :auto | :high | :low | :max | :medium | :off | :xhigh | nil | nil,
            retention: %{optional(atom() | binary()) => any()},
            sandbox_mode: :default | :read_only | :unrestricted | :workspace_write,
            session_idle_timeout_ms: :infinity | integer(),
            system_prompt: binary() | nil | nil,
            turn_idle_timeout_ms: :infinity | integer(),
            turn_runtime_timeout_ms: :infinity | integer()
          }
  end

  public_api Jido.Harness.Signal do
    @function replay_gap: 3
    @spec catalog() :: Jido.Signal.Catalog.t()
    @spec definitions() :: [module()]
    @spec kind(Jido.Signal.t()) :: atom() | nil
    @spec replay_gap(:process | :run | :session, String.t(), map(), map()) :: Jido.Signal.t()
    @spec run_terminal?(Jido.Signal.t() | String.t()) :: boolean()
    @spec sequence(Jido.Signal.t()) :: pos_integer()
    @spec session_terminal?(Jido.Signal.t() | String.t()) :: boolean()
    @spec terminal?(Jido.Signal.t() | String.t()) :: boolean()
    @spec turn_terminal?(Jido.Signal.t() | String.t()) :: boolean()
  end

  public_api Jido.Harness.StructuredOutput do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct isolation: :optional, max_output_bytes: :optional, schema: :required, schema_id: :required
    @type t() :: %Jido.Harness.StructuredOutput{
            isolation: :ephemeral_read_only,
            max_output_bytes: integer(),
            schema: map(),
            schema_id: binary()
          }
  end

  public_api Jido.Harness.TurnRequest do
    @spec new!(String.t() | keyword() | map() | t()) :: t()
    @spec new(String.t() | keyword() | map() | t()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @spec text(t()) :: String.t()
    @struct attachments: :optional,
            content: :optional,
            metadata: :optional,
            output_schema: :optional,
            prompt: :optional,
            provider_options: :optional,
            reasoning_effort: :optional
    @type t() :: %Jido.Harness.TurnRequest{
            attachments: [binary()],
            content: [%{optional(atom() | binary()) => any()}],
            metadata: %{optional(atom() | binary()) => any()},
            output_schema: %{optional(binary()) => any()} | nil | nil,
            prompt: binary() | nil | nil,
            provider_options: %{optional(atom() | binary()) => any()},
            reasoning_effort: :auto | :high | :low | :max | :medium | :off | :xhigh | nil | nil
          }
  end

  public_api Jido.Harness.TurnResult do
    @spec new!(keyword() | map()) :: t()
    @spec new(keyword() | map()) :: {:error, Jido.Harness.Error.t()} | {:ok, t()}
    @spec schema() :: Zoi.schema()
    @struct error: :optional,
            metadata: :optional,
            provider: :required,
            provider_session_id: :optional,
            session_id: :required,
            signals: :optional,
            status: :required,
            text: :optional,
            text_truncated?: :optional,
            turn_id: :required,
            usage: :optional
    @type t() :: %Jido.Harness.TurnResult{
            error: any() | nil | nil,
            metadata: map(),
            provider: atom(),
            provider_session_id: binary() | nil | nil,
            session_id: binary(),
            signals: [
              %Jido.Signal{
                data: term(),
                data_base64?: term(),
                data_present?: term(),
                datacontenttype: term(),
                dataschema: term(),
                extensions: term(),
                id: term(),
                source: term(),
                specversion: term(),
                subject: term(),
                time: term(),
                type: term()
              }
            ],
            status: :completed | :failed | :interrupted,
            text: binary(),
            text_truncated?: boolean(),
            turn_id: binary(),
            usage: map()
          }
  end

  public_api Mix.Tasks.JidoHarness.Chat do
  end

  public_api Mix.Tasks.JidoHarness.Check do
  end
end
