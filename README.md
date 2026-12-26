# Jido.Harness

[![CI](https://github.com/agentjido/jido_harness/actions/workflows/ci.yml/badge.svg)](https://github.com/agentjido/jido_harness/actions/workflows/ci.yml)
[![License](https://img.shields.io/github/license/agentjido/jido_harness.svg)](https://github.com/agentjido/jido_harness/blob/main/LICENSE)

Jido.Harness runs coding-agent CLIs from Elixir. It manages their processes and
returns common requests, native Jido Signals, results, and errors. Runs and
sessions use Agent Client Protocol (ACP) through Arbor ACP.

Use it to run one task, keep a conversation open, or start work and collect its
result later. Work belongs to the application supervision tree and can
continue after the caller exits. Output retention is bounded. Runs and sessions
do not survive a BEAM or host restart.

> This checkout is the `3.0.0-rc.1` release candidate. Test it with a Git
> dependency. Review the [version 3 migration guide](guides/migrations/migration_v3.md)
> and [dependency audit](guides/reference/dependencies.md#dependency-audit) before release use.

## Install

Add the dependency to your application's `mix.exs`:

```elixir
def deps do
  [
    {:jido_harness, github: "agentjido/jido_harness", branch: "main"}
  ]
end
```

Run `mix deps.get` and commit `mix.lock` to record the selected revision.
Use `ref:` with a full commit ID when you need a fixed source revision.

Compilation requires `make`, a C++17 compiler, and Erlang's `erl_interface`
headers and library. Harness builds its bundled native process helper from
source. See the [dependency reference](guides/reference/dependencies.md#bundled-native-process-engine).

Each provider needs an installed CLI, authentication, and an ACP entry point.
Some CLIs include ACP. Others need a separate adapter. Preview the installation
from an Elixir shell started with `iex -S mix`:

```elixir
Jido.Harness.install(:codex, dry_run: true)
```

The preview lists each command. Call `Jido.Harness.install(:codex)` without
`dry_run` to run them.

Check provider readiness without sending a prompt:

```console
mix jido_harness.check --providers codex --strict
```

From application code, `Jido.Harness.status(:codex)` returns the same readiness
as a `Jido.Harness.ProviderStatus`.

Follow [Getting started](guides/getting_started.md) for installation,
authentication, and application configuration.

## Run one task

```elixir
{:ok, %Jido.Harness.RunResult{status: :completed} = result} =
  Jido.Harness.run(:codex, "Reply with exactly: harness-ready",
    cwd: File.cwd!(),
    runtime_timeout_ms: 300_000,
    await_timeout: 320_000
  )

IO.puts(result.text)
```

This request uses a real provider and can consume API or subscription usage.
Check `result.status` when handling results: `{:ok, result}` can also contain a
failed or cancelled task. An await timeout stops the caller's wait; it does not
cancel the task.

## Choose an API

| Need | API | Guide |
| --- | --- | --- |
| Wait for one task | `Jido.Harness.run/3` | [One-shot requests](guides/runs.md#wait-for-one-run) |
| Start work and return later | `Jido.Harness.Run` | [Detached runs](guides/runs.md#start-a-detached-run) |
| Keep a multi-turn conversation | `Jido.Harness.Session` | [Interactive sessions](guides/interactive_sessions.md) |
| Manage a local executable | `Jido.Harness.Process` | [Managed processes](guides/managed_processes.md) |
| Start and manage remote Amp Orbs | `Jido.Harness.Amp` | [Amp Orbs](guides/amp_orbs.md) |

Resources have stable Harness IDs. You can inspect their state, stream or
replay Signals, wait for completion, cancel active work, and prune retained
results. See [Choose an API](guides/overview.md#choose-an-api).

## Providers

Built-in adapters cover Amp, Antigravity CLI (native and wrapper, experimental), Claude Code, Codex,
Cursor CLI, Gemini CLI, Grok, Kimi Code, Oh My Pi (experimental), OpenCode, Pi, and Z.AI. Options and capabilities differ between
providers. Unsupported options return an error.

The [provider guide](guides/providers.md) lists entry points, installation
requirements, model selection, and current isolation limits. No built-in
version 3 ACP profile advertises structured output.

## Components

| Component | Owner |
| --- | --- |
| [Runs](guides/runs.md) | Agent Jido Team |
| [Interactive sessions](guides/interactive_sessions.md) | Agent Jido Team |
| [Managed processes](guides/managed_processes.md) | Agent Jido Team |
| [Providers and adapters](guides/providers.md) | Agent Jido Team |
| [Replay stores](guides/replay_stores.md) | Agent Jido Team |
| [Amp Orbs](guides/amp_orbs.md) | Agent Jido Team |
| [Escript packaging](guides/escripts.md) | Agent Jido Team |

## Place in the Jido ecosystem

Harness owns coding-agent execution, process lifetime, and native Signals.
Arbor ACP owns the ACP protocol. Jido Connect owns service API integrations.
Application code owns provider selection, workspace setup, approval policy,
and decisions about the result.

Harness takes its public Signal types (`Jido.Signal`) from `jido` 3, which
consolidates Actions, Signals and AI into one package. It uses no Agent runtime
API and does not depend on `jido_connect`. See the
[architecture](guides/reference/architecture.md) and
[dependency reference](guides/reference/dependencies.md).

## Documentation

All guides, reference pages, migration instructions, and notebooks are under `guides/`.
Generated API documentation is written to the ignored `doc/` directory.

- [Overview](guides/overview.md): resource model and runtime guarantees.
- [Getting started](guides/getting_started.md): one provider and one request.
- [Operations](guides/operations.md): limits, telemetry, retention, and shutdown.
- [Amp Orbs](guides/amp_orbs.md): stateless remote Orb control through the Amp CLI.
- [Amp Orb scripts](examples/amp_orbs/README.md): run a `req_llm` pull request workflow.
- [Configuration reference](guides/reference/configuration_reference.md): application settings.
- [Escript packaging](guides/escripts.md): package the native process helper.
- [Testing](guides/testing.md): local fixtures and optional live contracts.

Runnable Livebooks are under `guides/livebooks/`:

- [One-shot requests](guides/livebooks/01_one_shot_requests.livemd).
- [Detached runs, streams, and replay](guides/livebooks/02_detached_runs.livemd).
- [Interactive sessions and managed processes](guides/livebooks/03_sessions_and_processes.livemd).

Provider cells use live CLIs. The managed-process example runs locally.

## Contribute

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, the file map, checks, and
release preparation.
