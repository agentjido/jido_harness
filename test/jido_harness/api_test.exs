defmodule Jido.Harness.APITest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Run

  test "keeps the root API focused on one-shot runs and provider discovery" do
    assert Jido.Harness.__info__(:functions) == [
             default_provider: 0,
             install: 1,
             install: 2,
             providers: 0,
             run: 1,
             run: 2,
             run: 3,
             status: 1,
             version: 0
           ]
  end

  test "run blocks for a normalized result" do
    assert {:ok, result} = Jido.Harness.run(:test, "ok", await_timeout: 5_000)
    assert result.status == :completed
    assert result.text == "fixture-ok"
    assert String.starts_with?(result.run_id, "run_")
  end

  @tag requirement: "an await timeout does not cancel the run"
  test "an await timeout returns without cancelling the run" do
    # Other tests start runs concurrently; this one carries its tag.
    tag = %{"test" => inspect(make_ref())}
    assert {:error, :timeout} = Jido.Harness.run(:test, %{prompt: "slow", metadata: tag}, await_timeout: 10)
    assert [%{state: :running} = info] = Enum.filter(Run.list(providers: [:test]), &(&1.metadata == tag))
    assert {:ok, %{status: :completed}} = Run.await(info.run_id, 5_000)
  end

  test "installation includes a required ACP adapter" do
    assert {:ok,
            %{
              status: :dry_run,
              components: %{
                cli: %{recipe: %{package: "@openai/codex"}},
                acp: %{recipe: %{package: "@agentclientprotocol/codex-acp@2.10.0"}}
              }
            }} = Jido.Harness.install(:codex, dry_run: true)
  end

  test "Cursor installation previews the official script without running it" do
    assert {:ok,
            %{
              provider: :cursor,
              status: :dry_run,
              components: %{
                acp: nil,
                cli: %{
                  status: :dry_run,
                  recipe: %{
                    source: "https://cursor.com/install",
                    steps: [
                      %{
                        executable: "curl",
                        argv: [
                          "--fail",
                          "--silent",
                          "--show-error",
                          "--location",
                          "--proto-redir",
                          "=https",
                          "https://cursor.com/install",
                          "--output",
                          "<temporary-file>"
                        ]
                      },
                      %{executable: "bash", argv: ["<temporary-file>"]}
                    ]
                  }
                }
              }
            }} = Jido.Harness.install(:cursor, dry_run: true)
  end

  test "omp installation previews the published shell installer without running it" do
    assert {:ok,
            %{
              provider: :omp,
              status: :dry_run,
              components: %{
                acp: nil,
                cli: %{
                  recipe: %{
                    source: "https://omp.sh/install",
                    steps: [
                      %{
                        executable: "curl",
                        argv: [
                          "--fail",
                          "--silent",
                          "--show-error",
                          "--location",
                          "--proto-redir",
                          "=https",
                          "https://omp.sh/install",
                          "--output",
                          "<temporary-file>"
                        ]
                      },
                      %{executable: "bash", argv: ["<temporary-file>"]}
                    ]
                  }
                }
              }
            }} = Jido.Harness.install(:omp, dry_run: true)
  end
end
