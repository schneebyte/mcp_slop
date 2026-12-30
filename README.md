# MCP server SDK for Elixir

This SDK targets **MCP 2026-07-28**. It supports **Elixir 1.20.5 on Erlang/OTP 29.2.1** exclusively. The exact stable pair is pinned in `.tool-versions`, Mix and CI. Update all three together when adopting a new release.

The [architecture](ARCHITECTURE.md) describes the design. [Mcp.Core](lib/mcp/core.ex) makes pure decisions about one exchange. [Mcp.Runtime](lib/mcp/runtime.ex) executes the resulting commands. The application supplies declarations, callbacks and trusted identity. Clients can issue a tool call immediately. There is no initialization step.

## Try it locally

With the pinned tools, Hex and Rebar installed, run the following from the repository root.

~~~sh
mix deps.get --check-locked
mix compile --warnings-as-errors
mix test --warnings-as-errors
~~~

[The sample server](examples/server.exs) implements one weather tool with sample data. Run a direct call over stdio with a single JSON object per line. Compile before starting a stdio process to keep build output out of the protocol stream.

~~~sh
tr -d '\n' < test/fixtures/call-tool-request.json | { cat; printf '\n'; } | mix run --no-compile examples/server.exs
~~~

Start the same example over Streamable HTTP with `mix run --no-compile examples/server.exs http`. In another terminal run

~~~sh
curl -sS http://127.0.0.1:4000/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' \
  -H 'Mcp-Name: get_weather' \
  --data-binary @test/fixtures/call-tool-request.json
~~~

Both should report a sunny sample forecast for New York. The HTTP example is local and unauthenticated. Mount the Plug at one endpoint in your application router. Bandit is a development and test dependency here. Bring an HTTP server in the consuming application.

## Define a server

Use `{:mcp_server, path: "../mcp_slop"}` as a local Mix dependency, adjusting the path to this checkout. Construct a server once and share the immutable value across requests.

~~~elixir
server = Mcp.Server.new(
  tools: [
    %{
      definition: %{
        "name" => "echo",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"text" => %{"type" => "string"}},
          "required" => ["text"]
        }
      },
      handler: fn args, _ctx -> {:ok, Mcp.Server.text(args["text"])} end
    }
  ]
)

Mcp.Transport.Stdio.run(server)
~~~

Use atom keys for SDK options and binary keys for wire data. Each entry has a `definition` and an arity-two `handler`. Add `grants: ["read"]` to require all listed grants. Templates also need a pure `match` predicate on the URI. Exact resource URIs take precedence over templates. Choose disjoint predicates.

| Option | Callback receives | Successful payload |
| --- | --- | --- |
| `tools` | Tool arguments, context | Tool content, optional structuredContent |
| `resources` or `templates` | Read parameters, context | Resource contents |
| `prompts` | Prompt arguments, context | Prompt messages |
| `completion` | Completion parameters, context | Completion object with values |

`completion` takes a function directly. The other options take lists. [Core tests](test/core_test.exs) demonstrate each form, including pagination, cache hints and multi-round calls. `Mcp.Handler` is an optional behaviour. The runtime supplies `ctx.principal`, `ctx.grants`, `ctx.capabilities`, `ctx.resume` and `ctx.progress.(number, message)`.

| Handler outcome | Meaning |
| --- | --- |
| `{:ok, result}` | A method result. The SDK sets resultType and server metadata. For tool execution failures return tool content with `"isError" => true`. |
| `{:error, code, message}` | A JSON-RPC error with a public message. |
| `{:input_required, requests, state}` | One or more keyed form or URL elicitations. The next call receives `ctx.resume.state` and `ctx.resume.responses`. |
| `{:task, job}` | Schedule JSON data with the configured Tasks backend when the client supports Tasks. |

For multi-round calls, configure `secret:` with a private 32-byte key shared by instances of this server. The SDK seals JSON state for five minutes and binds it to the principal, grants, method and arguments. Enforce single-use approvals in application storage where needed. Check for decline and cancel. For URL interactions independently verify completion and the user's identity. Keep credentials out of forms, job payloads and logs.

## Enable extensions

Pass a list of descriptors to `extensions:`. See [integration tests](test/integration_test.exs) for executable examples covering all three.

- [Tasks](lib/mcp/extensions/tasks.ex) uses `Mcp.Extensions.Tasks.new(MyJobs)`. Supervise `{Mcp.Extensions.Tasks.Backend, name: MyJobs, dir: private_directory, job: MyJob}` in the application. Implement [the job behaviour](lib/mcp/extensions/tasks/job.ex). Work can replay after a crash. Deduplicate external effects using the task ID and revision. The included backend is single-node, holds retained records in memory and needs a dedicated private directory with atomic rename and directory sync. Its default retention is one day.
- [Skills](lib/mcp/extensions/skills.ex) takes snapshots of named files including SKILL.md, computes manifests and serves the original bytes. Use `directory_read: true` to expose directory listings. This targets the beta specification and a restricted static URI layout.
- [Apps](lib/mcp/extensions/apps.ex) attaches `ui://` HTML resources to tools, with capability-aware metadata and text fallback. The host renders and sandboxes the view. Provide trusted assets and explicit grants.

With `subscriptions: true`, publish wire notifications locally using `Mcp.Runtime.publish(event)`. Set `topic:` and use `publish(event, topic)` to isolate deployments sharing a VM. Set the task backend's `publish:` callback to use the same topic. Clients can poll task state independently of notifications.

## Deployment and verification

For protected HTTP deployments configure [the auth adapter](lib/mcp/transport/http/auth.ex), trusted origins, TLS and a token verifier that checks issuer, signature and expiry. The SDK checks audience and scopes, issues challenges and supplies protected resource metadata. Mount the well-known routes as well as the MCP endpoint. Each distinct user needs a verified principal. Configure application policies for revocation and long-lived streams.

`Mcp.Core.start/3` and `step/3` can be run without starting the SDK application. The [boundary tests](test/boundaries_test.exs) check direct dependencies and the TypeScript method registry. Wire validators compile from the vendored JSON Schemas. The [pinned sources](ARCHITECTURE.md#source-baseline) cover the core schema, upstream request fixtures and independently versioned extensions. Upstream license files accompany the schemas in `schema/`.

Run `mix format --check-formatted` and `mix test --warnings-as-errors` before integrating changes. Tests include subprocess stdio, loopback HTTP, task recovery and replay properties. They establish local behavior. External client certification and distributed task execution are outside this test suite.
