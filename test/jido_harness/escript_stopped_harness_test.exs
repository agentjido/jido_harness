defmodule Jido.Harness.EscriptStoppedHarnessTest do
  # These tests stop the :jido_harness application, so no other test may run.
  use ExUnit.Case, async: false

  import Bitwise

  alias Jido.Harness.Error
  alias Jido.Harness.Escript
  alias Jido.Harness.TestHelpers

  # Starting the application again takes about a third of a second, so the
  # tests share one stop.
  setup_all do
    # Close what earlier tests left open, so stopping the application does not
    # crash their sessions.
    TestHelpers.cleanup_all()
    :ok = Application.stop(:jido_harness)
    on_exit(fn -> {:ok, _applications} = Application.ensure_all_started(:jido_harness) end)
  end

  setup do
    directory =
      Path.join(System.tmp_dir!(), "jido-harness-escript-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    {physical_path, 0} = System.cmd("pwd", ["-P"], cd: directory)
    directory = String.trim(physical_path)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
  end

  describe "with Harness stopped" do
    setup do
      native_process = Application.fetch_env(:jido_harness, :native_process)

      on_exit(fn ->
        case native_process do
          {:ok, value} -> Application.put_env(:jido_harness, :native_process, value)
          :error -> Application.delete_env(:jido_harness, :native_process)
        end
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
end
