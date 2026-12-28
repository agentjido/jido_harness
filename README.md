# Jido.Harness

[![CI](https://github.com/agentjido/jido_harness/actions/workflows/ci.yml/badge.svg)](https://github.com/agentjido/jido_harness/actions/workflows/ci.yml)
[![License](https://img.shields.io/github/license/agentjido/jido_harness.svg)](https://github.com/agentjido/jido_harness/blob/main/LICENSE)
[![Ecosystem](https://img.shields.io/badge/ecosystem-jido.run-0ea5e9.svg)](https://jido.run/ecosystem)
[![Discord](https://img.shields.io/badge/discord-join-5865F2.svg?logo=discord&logoColor=white)](https://jido.run/discord)

Jido.Harness is an Elixir library for applications that run coding-agent CLIs
such as Claude Code, Codex, and OpenCode. Each CLI has its own protocol, output,
and process behavior. Harness drives them all through the Agent Client Protocol
(ACP) and gives you one API: supervised runs and sessions that outlive their
caller, with results, errors, and output Signals in one shape.

Harness uses Jido 3 only for its `Jido.Signal` type, which Mix installs for you;
you don't need to build Jido agents to use it.
[Guides](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/overview.md) · [Jido ecosystem](https://jido.run/ecosystem)

> **Status:** Not yet published on Hex. This README documents the version 3
> release candidate at commit `d9c62ec` on `main` (`3.0.0-rc.1` in `mix.exs`).
> Install it from Git as shown below and expect API changes before 3.0.0. The
> older `v3.0.0-rc.1` Git tag predates this API, so don't pin to it. Coming from
> version 2? Read the [version 3 migration guide](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/migrations/migration_v3.md).

## Why Jido.Harness?

Calling a coding-agent CLI from Elixir usually starts with `System.cmd/3` or a Port, then
grows a parser for each CLI's output, cleanup code for its child processes, and a way to
find a task again after the request that started it has gone. Harness replaces that
per-CLI glue with one supervised runtime and one data model:

- **One call shape for thirteen CLIs.** `Jido.Harness.run/3` and `RunResult` are the same for
  every built-in profile. See the [Quick start](#quick-start) and [Providers](#providers-and-what-they-support).
- **Work that outlives its caller.** Runs belong to the application, so any process can stream
  or await them by ID. See [Start a run that outlives its caller](#start-a-run-that-outlives-its-caller).
- **Multi-turn sessions.** One provider process keeps context across turns, and follow-ups
  queue in order. See [Keep a conversation across turns](#keep-a-conversation-across-turns).
- **Safe process control.** Programs start from an argument list, never a shell string, and
  cancellation stops the whole process group. See [Run a local program without a shell](#run-a-local-program-without-a-shell).
- **No surprise bills or silent fallbacks.** Readiness checks send no prompt, and unsupported
  options return errors. See [Check a provider before you send work](#check-a-provider-before-you-send-work).

## Requirements

- Elixir 1.19 or later; see [Versions and support](#versions-and-support).
- `make`, a C and C++17 compiler, and Erlang's `erl_interface` headers and library, to
  build the native process helpers in Harness and its ACP dependency.
- Each provider's CLI and ACP entry point on the BEAM's `PATH`, signed in. The quick start
  uses OpenCode, which installs with npm and needs no account for its free models.

## Installation

Add `:jido_harness` to `deps/0` in `mix.exs`, pinned to the documented commit:

```elixir
def deps do
  [
    {:jido_harness,
     github: "agentjido/jido_harness", ref: "d9c62ec519483e358a38ddfce5dcd7dc264eb72d"}
  ]
end
```

Run `mix deps.get` and commit `mix.lock`. Harness starts its own supervisors
when your application starts, so no configuration is needed.

## Quick start

This example asks OpenCode to answer one prompt and prints the result. Install
the OpenCode CLI, which includes its ACP entry point, then check that Harness
can find it. The check sends no prompt:

```console
npm install --global opencode-ai
mix jido_harness.check --providers opencode --strict
```

The second command prints a table row with `yes` under `ready`. Save this as
`quickstart.exs` in your project and run `mix run quickstart.exs`:

```elixir
workspace = Path.join(System.tmp_dir!(), "harness-quickstart")
File.mkdir_p!(workspace)

{:ok, %Jido.Harness.RunResult{} = result} =
  Jido.Harness.run(:opencode, "Reply with exactly: harness-ready",
    cwd: workspace,
    model: "opencode/big-pickle",
    runtime_timeout_ms: 120_000,
    await_timeout: 130_000
  )

IO.inspect({result.status, result.text})
#=> {:completed, "harness-ready"}
```

The prompt goes to OpenCode's hosted Big Pickle model, which is
[free for a limited time](https://opencode.ai/docs/zen/) and may use prompts to
improve the model, so don't send private code. If it is no longer free, pick
another model from `opencode models`. A coding agent can read and edit files in
`cwd`, so the example gives it an empty temporary directory.

`{:ok, result}` means the run reached a terminal state, not that the task
succeeded. Check `result.status`, which can also be `:failed` or `:cancelled`.
An `await_timeout` stops your wait but not the run.

## How it works

Harness turns each request into a resource with its own ID, owned by
supervisors in the Harness application rather than by your process:

```text
your process
  │  run/3, Run.start/2, Session.start/3
  ▼
Harness supervisor
  └─ worker (owns the run_id or session_id)
       ├─ ACP entry point, in its own OS process group
       │    └─ provider CLI ──▶ model API
       └─ Signals 1, 2, 3, ... ──▶ memory tail + disk journal
                                     └─▶ stream, replay, await
```

- **Provider profile.** An adapter names a base CLI and its ACP entry point,
  which is either built into the CLI or a separate adapter program. It also
  declares which request options and session capabilities the profile supports.
- **Run.** One finite prompt that ends in one `RunResult`. `run/3` waits for
  it; `Jido.Harness.Run.start/2` returns a `run_id` right away.
- **Session.** One ACP process kept open for several turns. Each accepted turn
  has a `turn_id` and ends in a `TurnResult`.
- **Managed process.** Any local executable, started from an executable and
  argument list, with the same lifecycle and Signals but no provider.
- **Signal.** Every resource emits ordered `Jido.Signal` values. A cursor is the
  last sequence you read, so a reconnecting consumer resumes where it stopped.

Retention is bounded: each resource keeps a 1 MiB memory tail and a disk
journal of up to 256 MiB, and terminal resources are pruned after 24 hours by
default. Resources live in the current BEAM: Harness doesn't recover work after
a BEAM or host restart.

Harness owns process lifetime, ACP translation, timeouts, cancellation, and
retained output. [Arbor ACP](https://github.com/trust-arbor/arbor_acp) owns the
ACP wire protocol. Your application owns provider choice, workspace setup,
approval policy, retries, and durable job records.

| Need | API | Guide |
| --- | --- | --- |
| Wait for one task | `Jido.Harness.run/3` | [Runs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/runs.md) |
| Start work and return later | `Jido.Harness.Run` | [Runs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/runs.md#start-a-detached-run) |
| Keep a multi-turn conversation | `Jido.Harness.Session` | [Interactive sessions](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/interactive_sessions.md) |
| Manage a local executable | `Jido.Harness.Process` | [Managed processes](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/managed_processes.md) |
| Start and manage remote Amp Orbs | `Jido.Harness.Amp` | [Amp Orbs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/amp_orbs.md) |

## Examples

Each example is a script you run from your project with `mix run <file>`. The
first two send prompts to OpenCode's free Big Pickle model, set up as in the
[Quick start](#quick-start); model output varies, so their results show the
expected shape. The last two run locally and send no prompt.

### Start a run that outlives its caller

A web request or job can start a run and exit; any other process can then
follow it by `run_id`. This script starts the run from a short-lived task,
streams the run's Signals after that task has exited, and prunes the finished
run. Save it as `detached.exs`.

```elixir
workspace = Path.join(System.tmp_dir!(), "harness-quickstart")
File.mkdir_p!(workspace)

starter =
  Task.async(fn ->
    Jido.Harness.Run.start(:opencode, %{
      prompt:
        "Name three risks of running shell commands from a web request, one line each.",
      cwd: workspace,
      model: "opencode/big-pickle",
      runtime_timeout_ms: 120_000
    })
  end)

{:ok, run_id} = Task.await(starter)
IO.inspect(Process.alive?(starter.pid), label: "starter alive")

{:ok, stream} = Jido.Harness.Run.stream(run_id, cursor: 0)
kinds = stream |> Enum.map(&Jido.Harness.Signal.kind/1) |> Enum.dedup()
IO.inspect(kinds, label: "signals")

{:ok, result} = Jido.Harness.Run.await(run_id, 5_000)
IO.puts(result.text)
:ok = Jido.Harness.Run.prune(run_id)
```

It prints `starter alive: false`, then the Signal kinds in order, such as
`[:run_started, :provider_message, :thinking_delta, :output_text_delta, :usage, :run_completed]`,
then the model's three lines.
The stream ends when the run does; dropping it would not cancel the run.
[Runs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/runs.md)
covers listing, explicit replay pages, cancellation, and resuming provider
context.

### Keep a conversation across turns

A session keeps one OpenCode process open, so later turns see earlier ones.
`follow_up/2` queues a turn behind the active one. OpenCode takes its model
as a runtime setting, so the script sets it with `configure/2`. Save it as
`session.exs`.

```elixir
alias Jido.Harness.Session

workspace = Path.join(System.tmp_dir!(), "harness-quickstart")
File.mkdir_p!(workspace)

{:ok, session_id} =
  Session.start(:opencode, %{cwd: workspace, turn_runtime_timeout_ms: 120_000})

{:ok, %{state: :idle}} = Session.info(session_id)
:ok = Session.configure(session_id, %{model: "opencode/big-pickle"})

{:ok, first} =
  Session.send_message(
    session_id,
    "Remember the code word teal-falcon. Reply with: noted"
  )

{:ok, second} =
  Session.follow_up(session_id, "What was the code word? Reply with the word only.")

{:ok, first_turn} = Session.await(session_id, first, 130_000)
{:ok, second_turn} = Session.await(session_id, second, 130_000)
IO.inspect({first_turn.status, second_turn.status, String.trim(second_turn.text)})

:ok = Session.close(session_id)
:ok = Session.prune(session_id)
```

It prints `{:completed, :completed, "teal-falcon"}`: the second turn ran
after the first and remembered it. `close/1` stops the OpenCode process and
`prune/1` drops the retained history.
[Interactive sessions](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/interactive_sessions.md)
covers interrupts, approvals, resuming a saved conversation, and queue limits.

### Run a local program without a shell

`Jido.Harness.Process` supervises any executable with the same lifecycle and
Signals as provider work. This script pipes three lines through `sort`, then
starts a `sleep` and cancels it. It runs locally, sends no prompt, and needs
`sort` and `sleep` on the `PATH`. Save it as `process.exs`.

```elixir
alias Jido.Harness.{Process, Signal}

{:ok, sort} =
  Process.start(%{
    executable: "sort",
    argv: ["-r"],
    stdin: true,
    runtime_timeout_ms: 10_000
  })

:ok = Process.send_input(sort, "apple\ncherry\nbanana\n")
:ok = Process.close_input(sort)

{:ok, info} = Process.await(sort, 10_000)
{:ok, signals} = Process.replay(sort)

stdout =
  for s <- signals,
      Signal.kind(s) == :process_stdout,
      into: "",
      do: s.data["payload"]["data"]

IO.inspect({info.state, info.exit_status, stdout})

{:ok, sleeper} = Process.start(%{executable: "sleep", argv: ["60"], stdin: false})
:ok = Process.cancel(sleeper)
{:ok, cancelled} = Process.await(sleeper, 15_000)
IO.inspect(cancelled.state)
```

It prints `{:exited, 0, "cherry\nbanana\napple\n"}`, then `:cancelled`.
The arguments reach `sort` as a list, so no shell ever parses them.
Cancellation sends SIGINT, then SIGTERM, then SIGKILL to the whole process
group, waiting five seconds between steps by default.
[Managed processes](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/managed_processes.md)
covers environment control, PTYs, live streaming, and retention.

### Check a provider before you send work

Readiness checks and declarations cost nothing, so check them before you
choose a provider or an option. This script sends no prompt. Save it as
`readiness.exs`.

```elixir
for provider <- [:opencode, :codex] do
  {:ok, status} = Jido.Harness.status(provider)

  IO.inspect(
    {provider, Jido.Harness.ProviderStatus.ready?(status), status.authenticated}
  )
end

spec = Enum.find(Jido.Harness.providers(), &(&1.provider == :opencode))

capabilities =
  Map.take(spec.acp_agent.capabilities, [:load_session, :follow_up, :structured_output])

IO.inspect(Enum.sort(capabilities))

{:ok, plan} = Jido.Harness.install(:codex, dry_run: true)
IO.inspect(Enum.map([plan.components.cli, plan.components.acp], & &1.recipe.package))

{:error, %Jido.Harness.Error{} = error} =
  Jido.Harness.run(:opencode, "Reply with: ok", sandbox_mode: :read_only)

IO.inspect({error.category, error.details})
```

With OpenCode installed and Codex absent, it prints:

```text
{:opencode, true, :unknown}
{:codex, false, :unknown}
[follow_up: true, load_session: true, structured_output: false]
["@openai/codex", "@agentclientprotocol/codex-acp@2.10.0"]
{:validation, %{field: :sandbox_mode}}
```

`:unknown` authentication means the CLI keeps a cached login that inspection
can't prove; only a live request can. `install/2` with `dry_run: true` lists the
npm packages without running them; without it, Harness installs both the CLI
and its ACP adapter. The rejected `sandbox_mode` never reached OpenCode.
[Providers](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/providers.md#readiness)
covers readiness and option declarations.

## Providers and what they support

This revision ships thirteen provider profiles. `Jido.Harness.providers/0`
returns their declarations, and the
[provider guide](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/providers.md)
is the maintained inventory with entry points, setup, and limits.

| Profile maturity | Providers |
| --- | --- |
| Stable | Claude Code (`:claude`), Codex (`:codex`), Grok (`:grok`), Kimi Code (`:kimi`), OpenCode (`:opencode`) |
| Experimental | Amp (`:amp`), Antigravity CLI (`:antigravity`, `:antigravity_native`), Cursor CLI (`:cursor`), Gemini CLI (`:gemini`), Oh My Pi (`:omp`), Pi (`:pi`), Z.AI (`:zai`) |

Maturity is profile metadata, not proof that every CLI version passed a live
test. This README's examples ran live against OpenCode only. Differences that
affect your choice:

- **ACP entry point.** Gemini CLI, Grok, Kimi Code, OpenCode, Cursor CLI, Oh My
  Pi, and native Antigravity have ACP built in. Amp, Claude Code, Codex, Pi,
  Z.AI, and the Antigravity wrapper need a separate npm adapter, which
  `Jido.Harness.install/2` installs at a pinned version.
- **Options and capabilities.** Model selection, resume, attachments, usage,
  MCP configuration, and approvals differ by profile. Check
  `spec.normalized_options` and `spec.acp_agent.capabilities` as in
  [Check a provider before you send work](#check-a-provider-before-you-send-work).
- **Known limits.** No built-in profile supports structured output. Finite runs
  reject `approval_mode: :prompt`; use a session when your code must decide each
  permission request. Harness never retries paid work or falls back to another
  provider.
- **Your own provider.** An adapter module that implements
  `Jido.Harness.Adapter` and is registered under `:providers` gets the same
  runs and sessions. See
  [Custom adapters](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/custom_adapters.md).

Remote Amp Orbs are a separate interface: `Jido.Harness.Amp` drives the Amp CLI
without ACP to start and manage cloud threads. It needs `AMP_API_KEY`, creates
remote resources billed to that account, and was not run for this README. See
[Amp Orbs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/amp_orbs.md)
and the [Amp Orb scripts](https://github.com/agentjido/jido_harness/blob/d9c62ec/examples/amp_orbs/README.md).

## Configuration essentials

Harness needs no configuration to run the examples above. In an application,
set a default provider, per-provider defaults, and finite timeouts under
`:jido_harness`, usually in `config/config.exs`:

```elixir
config :jido_harness,
  default_provider: :opencode,
  provider_config: %{
    opencode: %{
      request_defaults: %{model: "opencode/big-pickle", runtime_timeout_ms: 300_000},
      retention: %{memory_bytes: 2 * 1_024 * 1_024}
    }
  }
```

With this, `Jido.Harness.run("Reply with exactly: ready", cwd: workspace)`
uses OpenCode and its defaults, and a value in the request overrides them.
Runtime and idle timeouts default to `:infinity`, so set them for production
work. Harness finds provider CLIs on the `PATH` of the BEAM process, which in
a release or service manager can differ from your shell's; run
`Jido.Harness.status/1` from that runtime to check. The
[configuration reference](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/reference/configuration_reference.md)
lists every key, and
[Operations](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/operations.md)
covers limits, telemetry, and shutdown.

## When to use something else

- Use [ReqLLM](https://hex.pm/packages/req_llm) when you want to call a model
  API directly and your code, not a coding-agent CLI, decides which tools run.
- Use [Jido Connect](https://github.com/agentjido/jido_connect) for service API
  integrations. Harness runs coding agents and doesn't wrap service APIs.
- Use [Arbor ACP](https://github.com/trust-arbor/arbor_acp) directly when you
  want the ACP protocol without Harness's supervision, retention, and provider
  profiles.
- Use `System.cmd/3` for a short command whose output you read once, when you
  don't need cancellation, streaming, or work that outlives the caller.

## Documentation

Harness isn't on HexDocs yet. These guides match the documented commit.

Start:

- [Getting started](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/getting_started.md): install one provider, check it, and make one request.
- [Overview](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/overview.md): resource IDs and runtime guarantees.
- [`Jido.Harness` module](https://github.com/agentjido/jido_harness/blob/d9c62ec/lib/jido_harness.ex): the public facade and its documentation.

Build:

- [Runs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/runs.md), [Interactive sessions](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/interactive_sessions.md), and [Managed processes](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/managed_processes.md): each resource's full lifecycle.
- [Approval-policy jobs](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/recipes/policy_jobs.md): decide each permission request in your own code.
- [Livebooks](https://github.com/agentjido/jido_harness/tree/d9c62ec/guides/livebooks): three notebooks for runs, streams and replay, sessions, and processes. Provider cells use live CLIs; the process cells run locally.

Operate and extend:

- [Operations](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/operations.md): limits, telemetry, retention, and shutdown.
- [Security](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/security.md): environment isolation, redaction, and sandbox limits.
- [Testing](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/testing.md): fake-CLI fixtures and live provider contracts.
- [Escript packaging](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/escripts.md): ship the native process helper in an escript.

## Versions and support

- Current release line: version 3, as the `3.0.0-rc.1` release candidate on
  `main`, installed from Git with `ref:` as in [Installation](#installation).
  It is not on Hex. The project follows Semantic Versioning; release
  candidates can change before 3.0.0.
- Supported: Elixir 1.19 or later (`~> 1.19`), tested in CI on Elixir 1.19
  with OTP 28 and Elixir 1.20 with OTP 29.
- Maintenance: features, fixes, and security fixes land on `main`. The
  repository has no release branches, so no older line receives fixes.
- Security: report vulnerabilities through
  [GitHub private vulnerability reporting](https://github.com/agentjido/jido_harness/security/advisories/new),
  not a public issue. The [security policy](https://github.com/agentjido/jido_harness/blob/main/SECURITY.md)
  says what to include and what to expect. Release notes are in the
  [changelog](https://github.com/agentjido/jido_harness/blob/main/CHANGELOG.md);
  before release use, review the
  [dependency audit](https://github.com/agentjido/jido_harness/blob/d9c62ec/guides/reference/dependencies.md#dependency-audit).

## Community and contributing

- [Join the Jido Discord](https://jido.run/discord)
- [Report an issue](https://github.com/agentjido/jido_harness/issues)
- [Contributing](https://github.com/agentjido/jido_harness/blob/main/CONTRIBUTING.md)

## License

[Apache-2.0](https://github.com/agentjido/jido_harness/blob/main/LICENSE). The
bundled erlexec process engine keeps its
[BSD-3-Clause license](https://github.com/agentjido/jido_harness/blob/main/vendor/erlexec/LICENSE).
