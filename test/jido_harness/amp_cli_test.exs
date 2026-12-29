defmodule Jido.Harness.AmpCLITest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Amp.{CLI, CLIConfig}
  alias Jido.Harness.Error

  describe "the production CLI runner" do
    setup do
      directory = Path.join(System.tmp_dir!(), "jido-harness-amp-cli-#{System.unique_integer([:positive])}")
      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)
      {:ok, directory: directory}
    end

    test "output that is not UTF-8 comes back as the original bytes", %{directory: directory} do
      script = script(directory, "bytes", "printf 'ok\\377'")
      {:ok, config} = config(script, timeout_ms: 5_000)

      assert {:ok, <<"ok", 255>>} = CLI.run([], config)
    end

    test "a non-zero exit is a provider error with the output tails", %{directory: directory} do
      script = script(directory, "fail", "printf partial\nprintf boom >&2\nexit 3")
      {:ok, config} = config(script, timeout_ms: 5_000)

      assert {:error, %Error{category: :provider, provider: :amp, message: "Amp CLI control command failed"} = error} =
               CLI.run([], config)

      assert error.details == %{state: :failed, exit_status: 3, stdout: "partial", stderr: "boom"}
    end

    test "only the last 8 KiB of failed command output is kept", %{directory: directory} do
      script = script(directory, "noisy", "head -c 9000 /dev/zero | tr '\\0' a\nprintf END\nexit 1")
      {:ok, config} = config(script, timeout_ms: 5_000)

      assert {:error, %Error{details: %{stdout: stdout, stderr: ""}}} = CLI.run([], config)
      assert byte_size(stdout) == 8_192
      assert String.ends_with?(stdout, "aaaEND")
    end

    test "a command that outlives its timeout is a timeout error", %{directory: directory} do
      script = script(directory, "slow", "printf started\nexec sleep 5")
      {:ok, config} = config(script, timeout_ms: 150)

      assert {:error, %Error{category: :timeout, message: "Amp CLI control command timed out", details: details}} =
               CLI.run([], config)

      assert details.state == :timed_out
      assert details.stdout == "started"
    end

    test "output beyond the configured byte limit is rejected", %{directory: directory} do
      script = script(directory, "large", "printf 0123456789")
      {:ok, config} = config(script, timeout_ms: 5_000, max_output_bytes: 4)

      assert {:error, %Error{category: :process, details: %{limit: 4, bytes: 10}} = error} = CLI.run([], config)
      assert error.message == "Amp CLI output exceeded the configured byte limit"
    end

    test "output larger than the replay read budget is rejected as incomplete", %{directory: directory} do
      script = script(directory, "flood", "head -c 1500000 /dev/zero | tr '\\0' a")
      {:ok, config} = config(script, timeout_ms: 5_000, max_output_bytes: 1)

      assert {:error,
              %Error{category: :process, details: %{gaps: gaps, next_cursor: next, output_cursor: total}} = error} =
               CLI.run([], config)

      assert error.message == "Amp CLI output exceeded the control response limit"
      assert gaps != [] or next < total
    end

    test "a missing executable fails without output" do
      {:ok, config} = config(missing_path(), timeout_ms: 5_000)

      assert {:error, %Error{category: :provider, details: details}} = CLI.run([], config)
      assert details == %{state: :failed, exit_status: nil, stdout: "", stderr: ""}
    end
  end

  # Every setting is explicit so the shell environment cannot change it. The
  # runner does not read the API key, so none is required.
  defp config(cli_path, options) do
    options = Keyword.merge([max_output_bytes: 8 * 1_024 * 1_024, cwd: File.cwd!()], options)
    CLIConfig.from_env([cli_path: cli_path] ++ options, false)
  end

  defp script(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp missing_path, do: Path.join(System.tmp_dir!(), "jido-harness-missing-#{System.unique_integer([:positive])}")
end
