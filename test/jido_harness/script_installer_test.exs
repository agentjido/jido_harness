defmodule Jido.Harness.ScriptInstallerTest do
  # These tests find the installer's processes by comparing the process list
  # before and after, so no other test may start processes meanwhile.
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

  defp installer(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/usr/bin/env bash\n#{body}\n")
    path
  end

  defp file_url(path), do: URI.to_string(%URI{scheme: "file", path: path})
  defp process_ids, do: Process.list() |> Enum.map(& &1.process_id) |> Enum.sort()
end
