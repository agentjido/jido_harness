defmodule Jido.Harness.EscriptTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Jido.Harness.Error
  alias Jido.Harness.Escript

  @child_code """
  [escript_path, cache_dir] = System.argv()
  Application.put_env(:jido_harness, :process_manager, %{journal_dir: Path.join(cache_dir, "journals")})

  with {:ok, helper_path} <-
         Jido.Harness.Escript.bootstrap_native(escript_path: escript_path, cache_dir: cache_dir),
       {:ok, _applications} <- Application.ensure_all_started(:jido_harness) do
    IO.puts("BOOTSTRAP_OK=" <> helper_path)
  else
    {:error, error} ->
      IO.puts(:stderr, Exception.message(error))
      System.halt(1)
  end
  """

  setup do
    directory =
      Path.join(System.tmp_dir!(), "jido-harness-escript-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    {physical_path, 0} = System.cmd("pwd", ["-P"], cd: directory)
    directory = String.trim(physical_path)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
  end

  test "a Mix escript extracts the current helper and starts jido_harness", %{directory: directory} do
    architecture = :erlang.system_info(:system_architecture) |> List.to_string()
    source = Path.join([:jido_harness |> :code.priv_dir() |> List.to_string(), "native", architecture, "exec-port"])
    binary = File.read!(source)
    {escript_path, environment} = build_escript(directory)
    {output, 0} = System.cmd(escript_path, [], env: environment, stderr_to_stdout: true)
    [helper_path] = Regex.run(~r/BOOTSTRAP_OK=(.+)/, output, capture: :all_but_first)

    assert File.read!(helper_path) == binary
    assert {:ok, stat} = File.stat(helper_path)
    assert (stat.mode &&& 0o111) != 0
    assert String.starts_with?(helper_path, Path.join([directory, "native", architecture]))
  end

  test "rejects an archive without a helper for the current architecture", %{directory: directory} do
    escript_path = Path.join(directory, "wrong-architecture.escript")

    assert :ok =
             :escript.create(String.to_charlist(escript_path), [
               :shebang,
               {:archive, [{~c"jido_harness/priv/native/wrong-architecture/exec-port", "not-executable"}], []}
             ])

    {output, status} = run_child(escript_path, directory)
    assert status == 1
    assert output =~ "does not contain a native process helper for the current architecture"
  end

  test "rejects invalid options and calls after Harness starts", %{directory: directory} do
    assert {:error, %Error{category: :configuration, message: "escript bootstrap options must be a keyword list"}} =
             Escript.bootstrap_native(:invalid)

    assert {:error, %Error{category: :configuration, message: "escript bootstrap options must be a keyword list"}} =
             Escript.bootstrap_native([:invalid])

    assert {:error, %Error{category: :configuration, message: message}} =
             Escript.bootstrap_native(escript_path: "unused", cache_dir: directory)

    assert message =~ "native process manager is already started"
  end

  test "rejects empty or non-path options before inspecting the escript", %{directory: directory} do
    assert {:error,
            %Error{
              category: :configuration,
              message: "escript_path must be a non-empty path",
              details: %{option: :escript_path}
            }} = Escript.bootstrap_native(escript_path: "", cache_dir: directory)

    assert {:error,
            %Error{
              category: :configuration,
              message: "cache_dir must be a non-empty path",
              details: %{option: :cache_dir}
            }} = Escript.bootstrap_erlexec(escript_path: directory, cache_dir: [])

    assert {:error, %Error{message: "cache_dir must be a non-empty path"}} =
             Escript.bootstrap_native(escript_path: directory, cache_dir: 42)
  end

  test "converts exceptions raised while reading options into configuration errors" do
    assert {:error,
            %Error{
              category: :configuration,
              message: "could not bootstrap the native helper from the escript",
              cause: %ArgumentError{},
              details: %{message: message}
            }} = Escript.bootstrap_native(escript_path: [:not_a_character])

    assert is_binary(message)
  end

  defp run_child(escript_path, cache_dir) do
    executable = System.find_executable("elixir") || raise "elixir executable is unavailable"

    code_paths =
      "_build/test/lib/*/ebin"
      |> Path.expand(File.cwd!())
      |> Path.wildcard()
      |> Enum.flat_map(&["-pa", &1])

    System.cmd(
      executable,
      code_paths ++ ["-e", @child_code, "--", escript_path, cache_dir],
      env: [{"SHELL", System.get_env("SHELL") || "/bin/sh"}],
      stderr_to_stdout: true
    )
  end

  defp build_escript(directory) do
    fixture = Path.expand("../support/fixtures/escript", __DIR__)
    escript_path = Path.join(directory, "jido-harness-escript-fixture")
    build_path = Path.join(directory, "build")
    File.cp_r!(Path.expand("_build/test", File.cwd!()), build_path, dereference_symlinks: true)
    # The Erlang compiler manifest holds absolute output paths, so the fixture
    # could remove the parent test VM's BEAM files through it. Without it the
    # fixture recompiles only the vendored Erlang sources and their dependents,
    # and reuses the copied Elixir and native helper builds.
    File.rm!(Path.join(build_path, "lib/jido_harness/.mix/compile.erlang"))

    environment = [
      {"JIDO_HARNESS_ESCRIPT_CACHE_DIR", directory},
      {"JIDO_HARNESS_ESCRIPT_PATH", escript_path},
      {"MIX_BUILD_PATH", build_path},
      {"MIX_DEPS_PATH", Path.expand("deps", File.cwd!())},
      {"MIX_ENV", "test"},
      {"SHELL", System.get_env("SHELL") || "/bin/sh"}
    ]

    assert {_output, 0} = System.cmd("mix", ["escript.build"], cd: fixture, env: environment, stderr_to_stdout: true)

    {escript_path, environment}
  end
end
