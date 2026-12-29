defmodule Jido.Harness.AdaptersHelpersTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Adapters.Helpers

  setup do
    directory = Path.join(System.tmp_dir!(), "jido-harness-installer-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, directory: directory}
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
end
