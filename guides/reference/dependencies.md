# Dependencies and audit

Runtime dependencies support Harness execution, validation, and observation.
They must preserve the [architecture boundary](architecture.md).

## Runtime dependencies

| Dependency | Purpose |
| --- | --- |
| `arbor_acp` | ACP messages, protocol validation, and request correlation |
| `telemetry` | Runtime observation |
| `zoi` | Validation and construction of public structs |
| `jason` | Journal encoding and local data |

Harness requires `arbor_acp ~> 1.0.0-rc.1` from Hex. It provides the
`Arbor.ACP.Client`, handler callbacks, and transport contract. Its required
`arbor_rpc` dependency supplies shared protocol primitives. Harness does not
need `arbor_acp_adapters` or `arbor_mcp`; it retains its own provider adapters
and managed-process transport.

Harness uses Zoi `0.20.1`. Jido `3.0.0-beta.3` requires Zoi `~> 0.19.0`.
The Mix override is temporary. Remove it when the selected Jido release
accepts Zoi `0.20.1`.

Harness requires `jido ~> 3.0.0-beta.3` for `Jido.Signal`. Jido 3 consolidates
Actions, Signals and AI into one package, so it brings its runtime dependencies
with it. Harness calls only the Signal and Codec modules.

`arbor_rpc` builds its own native subprocess helper on macOS and Linux and
requires a C17 compiler. Harness continues to use its bundled erlexec engine
for managed processes; this migration does not select Arbor's process backend.

Harness does not require provider SDKs, `jido_shell`, Sprites, or
Splode. Provider routing, workspace provisioning, retries, and durable job
storage belong to the host application.

Amp Orb control uses the installed Amp CLI. It does not add the Amp TypeScript
or Python SDK. Amp keeps the durable Orb and thread state.

## Bundled native process engine

Harness includes a private copy of erlexec 2.5.0 in `vendor/erlexec/`. It owns
subprocess pipes, PTY handling, process groups, signals, and cleanup. The Hex
package no longer depends on the external erlexec application.

The source is pinned to upstream commit
`d5c6d4ec2b5dd899c496e78c0aaa393651f80fdc`. `UPSTREAM.json` records the source
hashes and local patches. The original BSD license is included. Private
Erlang module and process names allow another application to use erlexec in
the same VM without a conflict.

A Mix compiler builds the C++17 helper from this source. Builds require make,
a C++17 compiler, and the Erlang `erl_interface` headers and library. Releases
include the built helper. Escripts use the [bootstrap function](../escripts.md)
to extract it before Harness starts.

The bundled source includes the process-group startup correction submitted
in [erlexec PR #210](https://github.com/saleyn/erlexec/pull/210). If a child
group assignment fails, it continues only when the requested group is already
set. A wrong group still causes startup to fail. There is no retry.

CI checks both outcomes with forced native errors on macOS and Linux. It also
checks concurrent startup, timeout cleanup, PTY behavior, and packaged helper
execution. The correction is part of the package; consumers need no private
patch installer.

The older Codex observation in
[issue #71](https://github.com/agentjido/jido_harness/issues/71) had no captured
stderr. Its cause remains unproven. Harness retains bounded process stderr
and lifecycle Signals for any recurrence.

## Dependency audit

The ACP-only dependency removes the former MCP HTTP dependency tree, including
Cowboy, Cowlib, Plug and JOSE. The Cowlib audit exceptions have been removed.
Run `mix hex.audit` before release and review any new advisories.

`mix hex.audit` does not cover the [separate ACP packages](../providers.md#separate-acp-packages).
Resolve those pins in an empty directory and run `npm audit` when a pin changes.

### zod advisory in ACP packages

[GHSA-mrhx-c7xc-m3w5](https://github.com/advisories/GHSA-mrhx-c7xc-m3w5)
affects zod before 4.6.6: validation of an oversized constrained collection
can exhaust memory. No zod 3 release corrects it.

The Amp profile pins `amp-acp@0.14.0`, the first release whose Amp SDK
requires zod 4.6.6 or later. Releases 0.9.0 through 0.13.0 resolve zod 3.
Compared with 0.9.0, this release:

- fails the turn when Amp reports an execution error, where 0.9.0 completed
  the turn with the error as text;
- rejects a session whose MCP server entries do not match the ACP schema.
  A stdio entry needs `name`, `command`, `args`, and an `env` list;
- runs turns in a long-lived Amp CLI process and requires a CLI that accepts
  `--stream-json-input` and `--stream-json-thinking`;
- reports context usage as `used` and `size`.

`pi-acp` requires zod `^3.25.0` in every release through 0.0.36, so the Pi
profile still resolves an affected zod and no pin corrects it. The exposure
remains until pi-acp requires zod 4.6.6 or later. Recheck with `npm audit`
before changing that pin.

## Dependency changes

The native Antigravity profile runs `agy acp --stdio` directly.
The Antigravity wrapper uses the `@simonepri/refined-antigravity-acp@1.6.3`
Node package. Its supervisor converts a known server panic to `end_turn`.
The bundled module at `priv/acp/antigravity.mjs` changes that response to an
ACP error before Harness receives it. The installed Node package stays
unchanged. This supervisor-specific correction is included in the Hex package
and release assets alongside the native process helper.

The Antigravity CI job runs the actual pinned wrapper against a fake backend.
It checks a failed turn and recovery on the next requested turn without
credentials, model requests, or automatic task retries.

A source override is appropriate only for a verified lifecycle or protocol
compatibility correction. Review shared dependency requirements before adding
an override in a host application.

For a provider-related dependency change, run fake-CLI protocol and cleanup
checks, the full unit suite, static analysis, documentation, and package
builds. Run affected live profiles as described in [Testing](../testing.md).

Changes to Arbor ACP require verification of the ACP APIs that Harness uses.
