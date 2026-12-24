defmodule Jido.Harness.FakeAmpCLIRunner do
  @moduledoc false
  @behaviour Jido.Harness.Amp.CLI

  alias Jido.Harness.Error

  @impl true
  def run(argv, config) do
    send(self(), {:amp_cli, argv, config})
    Process.get(:amp_cli_result, {:error, Error.execution("missing fake Amp CLI result")})
  end
end

defmodule Jido.Harness.AmpTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{Amp, Error}
  alias Jido.Harness.Amp.{CLI, CLIConfig, Command, Orb, OrbRequest, Status}

  @environment ~w(
    AMP_API_KEY
    AMP_CLI_PATH
    AMP_URL
    JIDO_HARNESS_AMP_CWD
    JIDO_HARNESS_AMP_FEATURES
    JIDO_HARNESS_AMP_LABELS
    JIDO_HARNESS_AMP_MAX_OUTPUT_BYTES
    JIDO_HARNESS_AMP_MODE
    JIDO_HARNESS_AMP_ORB_PROVIDER
    JIDO_HARNESS_AMP_ORB_SIZE
    JIDO_HARNESS_AMP_PROFILE
    JIDO_HARNESS_AMP_PROJECT
    JIDO_HARNESS_AMP_TIMEOUT_MS
    JIDO_HARNESS_AMP_VISIBILITY
  )

  setup do
    original_runner = Application.get_env(:jido_harness, :amp_cli_runner)
    original_environment = Map.new(@environment, &{&1, System.get_env(&1)})

    Enum.each(@environment, &System.delete_env/1)
    System.put_env("AMP_API_KEY", "sgamp_test_secret")
    System.put_env("AMP_CLI_PATH", "/bin/echo")
    Application.put_env(:jido_harness, :amp_cli_runner, Jido.Harness.FakeAmpCLIRunner)

    on_exit(fn ->
      if is_nil(original_runner),
        do: Application.delete_env(:jido_harness, :amp_cli_runner),
        else: Application.put_env(:jido_harness, :amp_cli_runner, original_runner)

      Enum.each(original_environment, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  test "reports stateless Orb-control readiness from the environment" do
    System.put_env("AMP_URL", "https://team.ampcode.app/")
    System.put_env("JIDO_HARNESS_AMP_PROJECT", "acme/widgets")
    System.put_env("JIDO_HARNESS_AMP_ORB_SIZE", "a1.large")
    System.put_env("JIDO_HARNESS_AMP_VISIBILITY", "private")
    System.put_env("JIDO_HARNESS_AMP_LABELS", "managed, release")

    assert {:ok,
            %Status{
              installed: true,
              authenticated: true,
              ready: true,
              executable: "/bin/echo",
              service_url: "https://team.ampcode.app/",
              project: "acme/widgets",
              orb_size: "a1.large",
              visibility: :private,
              labels: ["managed", "release"]
            }} = Amp.status()
  end

  test "rejects a short-lived or malformed token for stateless control" do
    System.put_env("AMP_API_KEY", "short-lived-session-token")

    assert {:ok, %Status{installed: true, authenticated: false, ready: false}} = Amp.status()
    assert {:error, %Error{category: :configuration, message: message}} = Amp.list_threads()
    assert message =~ "sgamp_"
  end

  test "starts an asynchronous Orb with environment defaults and explicit overrides" do
    System.put_env("JIDO_HARNESS_AMP_PROJECT", "acme/widgets")
    System.put_env("JIDO_HARNESS_AMP_MODE", "medium")
    System.put_env("JIDO_HARNESS_AMP_FEATURES", "fast")
    System.put_env("JIDO_HARNESS_AMP_LABELS", "managed")
    Process.put(:amp_cli_result, {:ok, "https://ampcode.com/threads/T-test-123\n"})

    assert {:ok, %Orb{thread_id: "T-test-123", url: "https://ampcode.com/threads/T-test-123"}} =
             Amp.start_orb("Run the release checks",
               orb_size: "a1.large",
               title: "Release checks",
               visibility: :private
             )

    assert_receive {:amp_cli, argv, %CLIConfig{cli_path: "/bin/echo", timeout_ms: 60_000}}

    assert argv == [
             "--no-color",
             "--no-notifications",
             "--no-ide",
             "--no-archive-after-execute",
             "-ox",
             "Run the release checks",
             "--project",
             "acme/widgets",
             "--orb-size",
             "a1.large",
             "--title",
             "Release checks",
             "--mode",
             "medium",
             "--visibility",
             "private",
             "--features",
             "fast",
             "--label",
             "managed"
           ]
  end

  test "continues an Orb by URL and returns the same thread reference" do
    Process.put(:amp_cli_result, {:ok, "https://ampcode.com/threads/T-existing-456\n"})

    assert {:ok, %Orb{thread_id: "T-existing-456"}} =
             Amp.continue_orb(
               "https://ampcode.com/threads/T-existing-456",
               "Check the deployment",
               labels: ["deploy"],
               attachments: ["/tmp/report.txt"]
             )

    assert_receive {:amp_cli, argv, %CLIConfig{}}

    assert argv == [
             "--no-color",
             "--no-notifications",
             "--no-ide",
             "--no-archive-after-execute",
             "threads",
             "continue",
             "T-existing-456",
             "-ox",
             "Check the deployment",
             "--label",
             "deploy",
             "--attach",
             "/tmp/report.txt"
           ]
  end

  test "lists and exports thread JSON without imposing an undocumented provider schema" do
    Process.put(:amp_cli_result, {:ok, ~s([{"id":"T-one","title":"First"}])})

    assert {:ok, [%{"id" => "T-one", "title" => "First"}]} =
             Amp.list_threads(include_archived: true, limit: 25, offset: 5)

    assert_receive {:amp_cli,
                    [
                      "--no-color",
                      "--no-notifications",
                      "--no-ide",
                      "threads",
                      "list",
                      "--json",
                      "--include-archived",
                      "--limit",
                      "25",
                      "--offset",
                      "5"
                    ], %CLIConfig{}}

    Process.put(:amp_cli_result, {:ok, ~s({"id":"T-one","messages":[]})})
    assert {:ok, %{"id" => "T-one", "messages" => []}} = Amp.export_thread("T-one")

    assert_receive {:amp_cli, ["--no-color", "--no-notifications", "--no-ide", "threads", "export", "T-one"],
                    %CLIConfig{}}
  end

  test "archives, restores, and explicitly deletes through thread commands" do
    Process.put(:amp_cli_result, {:ok, "ok\n"})

    assert :ok = Amp.archive_thread("T-one")
    assert_receive {:amp_cli, argv, %CLIConfig{}}
    assert List.last(argv) == "T-one"
    assert Enum.take(argv, -3) == ["threads", "archive", "T-one"]

    assert :ok = Amp.unarchive_thread("T-one")
    assert_receive {:amp_cli, argv, %CLIConfig{}}
    assert Enum.take(argv, -4) == ["threads", "archive", "T-one", "--unarchive"]

    assert :ok = Amp.delete_thread("T-one")
    assert_receive {:amp_cli, argv, %CLIConfig{}}
    assert Enum.take(argv, -3) == ["threads", "delete", "T-one"]
  end

  test "validates requests, thread references, options, and required access tokens" do
    assert {:ok, %OrbRequest{visibility: :workspace}} =
             OrbRequest.new(%{"prompt" => "Work", "visibility" => "workspace"})

    assert {:error, %Error{category: :validation}} = Amp.start_orb(" ")
    assert {:error, %Error{category: :validation}} = Amp.continue_orb("not-a-thread", "Work")
    assert {:error, %Error{category: :validation}} = Amp.list_threads(limit: 0)
    assert {:error, %Error{category: :validation}} = Amp.archive_thread("T-one", unknown: true)

    System.delete_env("AMP_API_KEY")
    assert {:error, %Error{category: :configuration, message: message}} = Amp.list_threads()
    assert message =~ "AMP_API_KEY"
  end

  test "runs production CLI commands through the managed process layer" do
    Application.put_env(:jido_harness, :amp_cli_runner, CLI)
    assert {:ok, config} = CLIConfig.from_env(timeout_ms: 5_000, max_output_bytes: 1_024)

    assert {:ok, "managed-control\n"} = CLI.run(["managed-control"], config)
  end

  test "status reports a missing CLI as not installed and not ready" do
    System.put_env("AMP_CLI_PATH", missing_path())

    assert {:ok, %Status{installed: false, authenticated: true, ready: false, executable: nil}} = Amp.status()
  end

  test "status surfaces invalid environment defaults" do
    System.put_env("JIDO_HARNESS_AMP_TIMEOUT_MS", "soon")
    assert {:error, %Error{category: :configuration, message: message}} = Amp.status()
    assert message == "JIDO_HARNESS_AMP_TIMEOUT_MS must be a positive integer"

    System.delete_env("JIDO_HARNESS_AMP_TIMEOUT_MS")
    System.put_env("JIDO_HARNESS_AMP_VISIBILITY", "public")
    assert {:error, %Error{category: :validation, details: %{visibility: "public"}}} = Amp.status()
  end

  test "transport configuration rejects non-positive limits, blank CLI paths, and missing directories" do
    System.put_env("JIDO_HARNESS_AMP_MAX_OUTPUT_BYTES", "0")

    assert {:error, %Error{category: :configuration, provider: :amp, details: %{value: 0}} = error} =
             CLIConfig.from_env()

    assert error.message == "JIDO_HARNESS_AMP_MAX_OUTPUT_BYTES must be a positive integer"

    assert {:error, %Error{message: "timeout_ms must be a positive integer", details: %{value: -1}}} =
             CLIConfig.from_env(timeout_ms: -1, max_output_bytes: 10)

    assert {:error, %Error{message: "AMP_CLI_PATH must be a non-empty executable name or path"}} =
             CLIConfig.from_env(cli_path: "  ", max_output_bytes: 10)

    missing = missing_path()

    assert {:error, %Error{message: "JIDO_HARNESS_AMP_CWD must be an existing directory", details: %{cwd: ^missing}}} =
             CLIConfig.from_env(cwd: missing, max_output_bytes: 10)

    System.put_env("AMP_API_KEY", "sgamp_ ")
    assert {:error, %Error{message: "AMP_API_KEY must be an sgamp_ access token"}} = CLIConfig.from_env()
    refute CLIConfig.authenticated?()
  end

  test "rejects invalid list, continue, and thread options before running the CLI" do
    assert {:error, %Error{category: :validation, message: "include_archived must be a boolean"}} =
             Amp.list_threads(include_archived: "yes")

    assert {:error, %Error{message: "offset must be a non-negative integer"}} = Amp.list_threads(offset: -1)

    assert {:error, %Error{message: "unknown Amp control option", details: %{key: :sort}}} =
             Amp.list_threads(sort: :asc)

    assert {:error, %Error{message: "Amp thread must be a T- identifier or thread URL"}} = Amp.export_thread(nil)
    assert {:error, %Error{message: "prompt must be a non-empty string"}} = Amp.continue_orb("T-one", "   ")
    assert {:error, %Error{message: "prompt must be a non-empty string"}} = Amp.continue_orb("T-one", :prompt)
    assert {:error, %Error{message: "labels must be a list of strings"}} = Amp.continue_orb("T-one", "Go", labels: "x")

    assert {:error, %Error{message: "list values must be non-empty strings"}} =
             Amp.continue_orb("T-one", "Go", attachments: [""])

    refute_received {:amp_cli, _argv, _config}
  end

  test "reports CLI output that is not a thread URL or the expected JSON shape" do
    Process.put(:amp_cli_result, {:error, Error.new(:provider, "cli refused")})
    assert {:error, %Error{message: "cli refused"}} = Amp.archive_thread("https://ampcode.com/threads/T-one")
    assert_receive {:amp_cli, argv, %CLIConfig{}}
    assert Enum.take(argv, -3) == ["threads", "archive", "T-one"]

    Process.put(:amp_cli_result, {:ok, "queued without a link\n"})

    assert {:error, %Error{category: :provider, message: "Amp CLI did not return a thread URL"}} =
             Amp.start_orb("Work")

    Process.put(:amp_cli_result, {:ok, "not json"})

    assert {:error,
            %Error{category: :provider, message: "Amp thread list was not valid JSON", cause: %Jason.DecodeError{}}} =
             Amp.list_threads()

    Process.put(:amp_cli_result, {:ok, ~s({"threads":[]})})
    assert {:error, %Error{message: "Amp thread list was not a JSON array"}} = Amp.list_threads()

    Process.put(:amp_cli_result, {:ok, ~s([])})
    assert {:error, %Error{message: "Amp thread export was not a JSON object"}} = Amp.export_thread("T-one")
  end

  test "Orb requests normalize string keys and reject unknown or malformed values" do
    assert %OrbRequest{prompt: "Work", project: "acme/app", visibility: :group, labels: ["a"]} =
             OrbRequest.new!(prompt: "Work", project: "acme/app", visibility: "group", labels: ["a"])

    assert {:error, %Error{message: "unknown Amp Orb request option", details: %{key: "branch"}}} =
             OrbRequest.new(%{"prompt" => "Work", "branch" => "main"})

    assert {:error, %Error{message: "unknown Amp Orb request option", details: %{key: :branch}}} =
             OrbRequest.new(prompt: "Work", branch: "main")

    assert {:error, %Error{message: "invalid Amp thread visibility", details: %{visibility: "public"}}} =
             OrbRequest.new(prompt: "Work", visibility: "public")

    assert {:error, %Error{message: "invalid Amp Orb request"}} = OrbRequest.new(prompt: "Work", visibility: :public)
    assert {:error, %Error{message: "title must be a non-empty string"}} = OrbRequest.new(prompt: "Work", title: " ")
    assert {:error, %Error{message: "prompt must be a non-empty string"}} = OrbRequest.new(%{})

    assert {:error, %Error{message: "features must contain non-empty strings"}} =
             OrbRequest.new(prompt: "Work", features: "fast")

    assert {:error, %Error{message: "Amp Orb request must be a map or keyword list"}} = OrbRequest.new(["Work"])

    assert {:error, %Error{message: "Amp Orb request must be a map or keyword list", details: %{value: ~s("Work")}}} =
             OrbRequest.new("Work")

    assert_raise Error, "unknown Amp Orb request option", fn -> OrbRequest.new!(%{1 => "Work"}) end
  end

  test "Orb references require a thread ID and URL" do
    assert %Orb{thread_id: "T-one", url: "https://ampcode.com/threads/T-one"} =
             Orb.new!(%{thread_id: "T-one", url: "https://ampcode.com/threads/T-one"})

    assert {:error, %Error{category: :validation, message: "invalid Amp Orb reference"}} = Orb.new(thread_id: "T-one")
    assert_raise Error, "invalid Amp Orb reference", fn -> Orb.new!(thread_id: 1, url: "x") end
  end

  test "commands omit empty options and render every optional start flag" do
    request = %OrbRequest{
      prompt: "Work",
      project: "",
      orb_provider: "aws",
      profile: "ci",
      features: [],
      labels: [],
      attachments: ["/tmp/a.txt"]
    }

    assert Command.start(request) == [
             "--no-color",
             "--no-notifications",
             "--no-ide",
             "--no-archive-after-execute",
             "-ox",
             "Work",
             "--orb-provider",
             "aws",
             "--profile",
             "ci",
             "--attach",
             "/tmp/a.txt"
           ]

    assert Command.list([]) == ["--no-color", "--no-notifications", "--no-ide", "threads", "list", "--json"]
    assert Command.list(include_archived: false, offset: 0) |> Enum.take(-2) == ["--offset", "0"]
  end

  describe "the production CLI runner" do
    setup do
      Application.put_env(:jido_harness, :amp_cli_runner, CLI)
      directory = Path.join(System.tmp_dir!(), "jido-harness-amp-cli-#{System.unique_integer([:positive])}")
      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)
      {:ok, directory: directory}
    end

    test "output that is not UTF-8 comes back as the original bytes", %{directory: directory} do
      script = script(directory, "bytes", "printf 'ok\\377'")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 5_000)

      assert {:ok, <<"ok", 255>>} = CLI.run([], config)
    end

    test "a non-zero exit is a provider error with the output tails", %{directory: directory} do
      script = script(directory, "fail", "printf partial\nprintf boom >&2\nexit 3")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 5_000)

      assert {:error, %Error{category: :provider, provider: :amp, message: "Amp CLI control command failed"} = error} =
               CLI.run([], config)

      assert error.details == %{state: :failed, exit_status: 3, stdout: "partial", stderr: "boom"}
    end

    test "only the last 8 KiB of failed command output is kept", %{directory: directory} do
      script = script(directory, "noisy", "head -c 9000 /dev/zero | tr '\\0' a\nprintf END\nexit 1")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 5_000)

      assert {:error, %Error{details: %{stdout: stdout, stderr: ""}}} = CLI.run([], config)
      assert byte_size(stdout) == 8_192
      assert String.ends_with?(stdout, "aaaEND")
    end

    test "a command that outlives its timeout is a timeout error", %{directory: directory} do
      script = script(directory, "slow", "printf started\nexec sleep 5")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 150)

      assert {:error, %Error{category: :timeout, message: "Amp CLI control command timed out", details: details}} =
               CLI.run([], config)

      assert details.state == :timed_out
      assert details.stdout == "started"
    end

    test "output beyond the configured byte limit is rejected", %{directory: directory} do
      script = script(directory, "large", "printf 0123456789")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 5_000, max_output_bytes: 4)

      assert {:error, %Error{category: :process, details: %{limit: 4, bytes: 10}} = error} = CLI.run([], config)
      assert error.message == "Amp CLI output exceeded the configured byte limit"
    end

    test "output larger than the replay read budget is rejected as incomplete", %{directory: directory} do
      script = script(directory, "flood", "head -c 1500000 /dev/zero | tr '\\0' a")
      {:ok, config} = CLIConfig.from_env(cli_path: script, timeout_ms: 5_000, max_output_bytes: 1)

      assert {:error,
              %Error{category: :process, details: %{gaps: gaps, next_cursor: next, output_cursor: total}} = error} =
               CLI.run([], config)

      assert error.message == "Amp CLI output exceeded the control response limit"
      assert gaps != [] or next < total
    end

    test "a missing executable fails without output" do
      {:ok, config} = CLIConfig.from_env(cli_path: missing_path(), timeout_ms: 5_000)

      assert {:error, %Error{category: :provider, details: details}} = CLI.run([], config)
      assert details == %{state: :failed, exit_status: nil, stdout: "", stderr: ""}
    end
  end

  defp script(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp missing_path, do: Path.join(System.tmp_dir!(), "jido-harness-missing-#{System.unique_integer([:positive])}")
end
