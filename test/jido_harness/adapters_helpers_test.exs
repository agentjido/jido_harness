defmodule Jido.Harness.AdaptersHelpersTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.{Adapters.Helpers, Error, Process}

  setup do
    directory = Path.join(System.tmp_dir!(), "jido-harness-installer-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
  end

  test "script installers return output and prune their managed processes", %{directory: directory} do
    source = installer(directory, "success.sh", "printf installer-ok")
    existing_ids = process_ids()

    assert {:ok, %{provider: :fixture, status: :installed, output: "installer-ok"}} =
             Helpers.install_script(:fixture, file_url(source), timeout: 5_000)

    assert process_ids() == existing_ids
  end

  test "script installer failures include output and prune their managed processes", %{directory: directory} do
    source = installer(directory, "failure.sh", "printf installer-error >&2\nexit 7")
    existing_ids = process_ids()

    assert {:error,
            %Error{
              category: :process,
              details: %{state: :failed, status: 7, output: "installer-error"}
            }} = Helpers.install_script(:fixture, file_url(source), timeout: 5_000)

    assert process_ids() == existing_ids
  end

  test "a script installer that outlives its timeout is cancelled instead of pruned", %{directory: directory} do
    source = installer(directory, "slow.sh", "sleep 5")
    existing_ids = process_ids()

    assert {:error, :timeout} = Helpers.install_script(:fixture, file_url(source), timeout: 150)

    assert [installer_id] = process_ids() -- existing_ids
    assert {:ok, %{state: :cancelled}} = Process.await(installer_id, 5_000)
    assert :ok = Process.prune(installer_id)
  end

  test "install recipes are returned without running anything in dry-run mode" do
    existing_ids = process_ids()

    assert {:ok,
            %{
              provider: :fixture,
              status: :dry_run,
              recipe: %{
                executable: "npm",
                argv: ["install", "-g", "--force", "fixture@1.0.0"],
                package: "fixture@1.0.0"
              }
            }} = Helpers.install_npm(:fixture, "fixture@1.0.0", [dry_run: true], ["--force"])

    assert {:ok, %{status: :dry_run, recipe: %{source: "https://example.invalid/i.sh", steps: [download, run]}}} =
             Helpers.install_script(:fixture, "https://example.invalid/i.sh", dry_run: true)

    assert download == %{
             executable: "curl",
             argv: [
               "--fail",
               "--silent",
               "--show-error",
               "--location",
               "--proto-redir",
               "=https",
               "https://example.invalid/i.sh",
               "--output",
               "<temporary-file>"
             ]
           }

    assert run == %{executable: "bash", argv: ["<temporary-file>"]}
    assert process_ids() == existing_ids
  end

  test "provider options keep allowed atom and string keys only" do
    options = %{:model => "m", "effort" => "high", "unknown" => 1, :other => 2}
    assert Helpers.provider_options(options, [:model, :effort]) == %{model: "m", effort: "high"}
  end

  test "an infinite timeout becomes the largest process timer and integers pass through" do
    assert Helpers.finite_timeout(:infinity) == 2_147_483_647
    assert Helpers.finite_timeout(1_234) == 1_234
  end

  describe "status probes" do
    test "authentication is true only when a listed variable is non-empty", %{directory: directory} do
      cli = installer(directory, "cli", "echo 1.0.0")
      File.chmod!(cli, 0o755)
      present = "JIDO_HARNESS_HELPERS_TEST_KEY_#{System.unique_integer([:positive])}"
      blank = present <> "_BLANK"
      System.put_env(present, "secret")
      System.put_env(blank, "")

      on_exit(fn ->
        System.delete_env(present)
        System.delete_env(blank)
      end)

      assert {:ok, %{authenticated: true, smoke_ready: true}} = Helpers.status(:fixture, cli, [blank, present], %{})
      assert {:ok, %{authenticated: :unknown, smoke_ready: true}} = Helpers.status(:fixture, cli, [blank], %{})
    end

    test "a CLI path from the named environment variable is used when config has none", %{directory: directory} do
      cli = installer(directory, "env-cli", "echo env-cli 2.0")
      File.chmod!(cli, 0o755)
      variable = "JIDO_HARNESS_HELPERS_TEST_PATH_#{System.unique_integer([:positive])}"
      System.put_env(variable, cli)
      on_exit(fn -> System.delete_env(variable) end)

      assert {:ok, %{executable: ^cli, version: "env-cli 2.0"}} =
               Helpers.status(:fixture, "not-a-real-default-cli", [], %{}, cli_path_env: variable)
    end

    test "a version probe that exits non-zero marks the CLI installed but incompatible", %{directory: directory} do
      cli = installer(directory, "broken", "echo broken >&2\nexit 4")
      File.chmod!(cli, 0o755)

      assert {:ok, status} = Helpers.status(:fixture, cli, [], %{})
      assert status.installed == true
      assert status.compatible == false
      assert status.smoke_ready == false
      assert status.executable == cli
      assert status.version == nil
      assert status.error == {:exit_status, 4}
    end

    test "the compatibility probe must print the expected pattern", %{directory: directory} do
      cli = installer(directory, "compat", ~s(if [ "$1" = "--help" ]; then echo "usage: acp mode"; else echo 3.0; fi))
      File.chmod!(cli, 0o755)

      assert {:ok, %{compatible: true, version: "3.0"}} =
               Helpers.status(:fixture, cli, [], %{},
                 compatibility_argv: ["--help"],
                 compatibility_pattern: "acp mode"
               )

      assert {:ok, %{compatible: false, error: {:incompatible_cli, "--stdio"}}} =
               Helpers.status(:fixture, cli, [], %{},
                 compatibility_argv: ["--help"],
                 compatibility_pattern: "--stdio"
               )

      assert {:ok, %{compatible: false, error: :invalid_compatibility_probe}} =
               Helpers.status(:fixture, cli, [], %{}, compatibility_argv: "--help", compatibility_pattern: "acp")

      assert {:ok, %{compatible: true}} =
               Helpers.status(:fixture, cli, [], %{}, compatibility_argv: ["--help"])
    end

    test "a failing compatibility probe reports its exit status", %{directory: directory} do
      cli = installer(directory, "compat-fail", ~s(if [ "$1" = "--help" ]; then exit 9; else echo 3.0; fi))
      File.chmod!(cli, 0o755)

      assert {:ok, %{installed: true, compatible: false, error: {:exit_status, 9}}} =
               Helpers.status(:fixture, cli, [], %{}, compatibility_argv: ["--help"], compatibility_pattern: "x")
    end
  end

  defp installer(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/usr/bin/env bash\n#{body}\n")
    path
  end

  defp file_url(path), do: URI.to_string(%URI{scheme: "file", path: path})
  defp process_ids, do: Process.list() |> Enum.map(& &1.process_id) |> Enum.sort()
end
