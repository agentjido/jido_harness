defmodule Jido.Harness.EscriptTest do
  use ExUnit.Case, async: false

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

  describe "with Harness stopped" do
    setup do
      native_process = Application.fetch_env(:jido_harness, :native_process)
      :ok = Application.stop(:jido_harness)

      on_exit(fn ->
        case native_process do
          {:ok, value} -> Application.put_env(:jido_harness, :native_process, value)
          :error -> Application.delete_env(:jido_harness, :native_process)
        end

        {:ok, _applications} = Application.ensure_all_started(:jido_harness)
      end)

      architecture = :erlang.system_info(:system_architecture) |> List.to_string()
      {:ok, architecture: architecture}
    end

    test "extracts the current helper into a private content-addressed cache and configures it",
         %{directory: directory, architecture: architecture} do
      escript_path =
        write_escript(directory, "valid.escript", [
          {"lib/jido_harness/priv/native/#{architecture}/exec-port", "helper-v1"},
          {"lib/jido_harness/priv/native/other-architecture/exec-port", "other"},
          {"lib/jido_harness/ebin/jido_harness.app", "app"}
        ])

      cache_dir = Path.join(directory, "cache")

      assert {:ok, path} =
               Escript.bootstrap_native(escript_path: String.to_charlist(escript_path), cache_dir: cache_dir)

      fingerprint = "9-" <> Integer.to_string(:erlang.phash2("helper-v1"), 16)
      assert path == Path.join([cache_dir, "native", architecture, fingerprint, "exec-port"])
      assert File.read!(path) == "helper-v1"
      assert (File.stat!(path).mode &&& 0o777) == 0o700
      assert (File.stat!(Path.dirname(path)).mode &&& 0o777) == 0o700
      assert Keyword.fetch!(Application.get_env(:jido_harness, :native_process), :portexe) == path

      # A second bootstrap reuses identical content and repairs tampered content.
      assert {:ok, ^path} = Escript.bootstrap_erlexec(escript_path: escript_path, cache_dir: cache_dir)
      File.write!(path, "tampered")
      assert {:ok, ^path} = Escript.bootstrap_native(escript_path: escript_path, cache_dir: cache_dir)
      assert File.read!(path) == "helper-v1"
      assert File.ls!(Path.dirname(path)) == ["exec-port"]
    end

    test "rejects missing escripts, escripts without archives, and corrupt archives",
         %{directory: directory} do
      missing = Path.join(directory, "missing.escript")

      assert {:error,
              %Error{
                category: :configuration,
                message: "could not read the escript archive",
                details: %{path: ^missing}
              }} =
               Escript.bootstrap_native(escript_path: missing, cache_dir: directory)

      source_only = Path.join(directory, "source.escript")

      :ok =
        :escript.create(String.to_charlist(source_only), [:shebang, {:source, "main(_) -> ok.\n"}])

      assert {:error, %Error{message: "escript does not contain an archive", details: %{path: ^source_only}}} =
               Escript.bootstrap_native(escript_path: source_only, cache_dir: directory)

      unrecognized = Path.join(directory, "unrecognized.escript")
      :ok = :escript.create(String.to_charlist(unrecognized), [:shebang, {:archive, "not a zip archive"}])

      assert {:error, %Error{message: "escript does not contain an archive"}} =
               Escript.bootstrap_native(escript_path: unrecognized, cache_dir: directory)

      corrupt = Path.join(directory, "corrupt.escript")
      :ok = :escript.create(String.to_charlist(corrupt), [:shebang, {:archive, <<"PK", 3, 4, "truncated">>}])

      assert {:error, %Error{category: :configuration, message: "could not inspect the escript archive"}} =
               Escript.bootstrap_native(escript_path: corrupt, cache_dir: directory)
    end

    test "rejects archives with missing or ambiguous helpers for the current architecture",
         %{directory: directory, architecture: architecture} do
      missing =
        write_escript(directory, "missing-helper.escript", [
          {"jido_harness/priv/native/#{architecture}/not-exec-port", "x"},
          {"jido_harness/priv/#{architecture}/exec-port", "x"}
        ])

      unrelated = "jido_harness/priv/#{architecture}/exec-port"

      assert {:error,
              %Error{
                message: "escript does not contain a native process helper for the current architecture",
                details: %{architecture: ^architecture, entries: [^unrelated]}
              }} = Escript.bootstrap_native(escript_path: missing, cache_dir: directory)

      ambiguous =
        write_escript(directory, "ambiguous.escript", [
          {"a/jido_harness/priv/native/#{architecture}/exec-port", "one"},
          {"b/jido_harness/priv/native/#{architecture}/exec-port", "two"}
        ])

      assert {:error,
              %Error{
                message: "escript contains multiple native process helpers for the current architecture",
                details: %{entries: entries}
              }} = Escript.bootstrap_native(escript_path: ambiguous, cache_dir: directory)

      assert Enum.sort(entries) == [
               "a/jido_harness/priv/native/#{architecture}/exec-port",
               "b/jido_harness/priv/native/#{architecture}/exec-port"
             ]
    end

    test "reports cache directories that cannot be created", %{directory: directory, architecture: architecture} do
      escript_path =
        write_escript(directory, "valid.escript", [{"jido_harness/priv/native/#{architecture}/exec-port", "helper"}])

      blocked = Path.join(directory, "not-a-directory")
      File.write!(blocked, "file")

      assert {:error,
              %Error{
                category: :configuration,
                message: "could not write the native helper to the cache",
                details: %{path: path, reason: ":enotdir"}
              }} = Escript.bootstrap_native(escript_path: escript_path, cache_dir: blocked)

      assert String.starts_with?(path, Path.join([blocked, "native", architecture]))
    end
  end

  defp write_escript(directory, name, entries) do
    path = Path.join(directory, name)
    files = Enum.map(entries, fn {entry, content} -> {String.to_charlist(entry), content} end)
    :ok = :escript.create(String.to_charlist(path), [:shebang, {:archive, files, []}])
    path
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
    # Erlang compiler manifests contain absolute output paths. Compile Harness
    # afresh so the fixture cannot remove the parent test VM's BEAM files.
    File.rm_rf!(Path.join(build_path, "lib/jido_harness"))

    environment = [
      {"JIDO_HARNESS_ESCRIPT_CACHE_DIR", directory},
      {"JIDO_HARNESS_ESCRIPT_PATH", escript_path},
      {"MIX_BUILD_PATH", build_path},
      {"MIX_DEPS_PATH", Path.expand("deps", File.cwd!())},
      {"MIX_ENV", "test"},
      {"SHELL", System.get_env("SHELL") || "/bin/sh"}
    ]

    assert {_output, 0} = System.cmd("mix", ["deps.get"], cd: fixture, env: environment, stderr_to_stdout: true)
    assert {_output, 0} = System.cmd("mix", ["escript.build"], cd: fixture, env: environment, stderr_to_stdout: true)

    {escript_path, environment}
  end
end
