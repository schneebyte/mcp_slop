# Elixir MCP server SDK · architecture proposal

Target **2026-07-28 only**. Build one Mix project with explicit module boundaries. Make protocol decisions usable without starting an OTP application. Provide a standard supervised runtime, stdio and Streamable HTTP bindings and opt-in Tasks, Skills and Apps. Client orchestration, LLM execution, browser rendering and running an OAuth authorization server are outside the SDK.

## The unit of execution is one request

The [base protocol](https://modelcontextprotocol.io/specification/2026-07-28/basic) and [versioning rules](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning) make each request self-contained. Implement `server/discover` and let clients call any enabled method first. No `initialize`, session registry, sticky routing, compatibility with older revisions or independent server-to-client RPC. Omit [deprecated features](https://modelcontextprotocol.io/specification/2026-07-28/deprecated) including roots, sampling and protocol logging. Keep ordinary application logging.

| Lifetime | Owner | State |
| --- | --- | --- |
| Server configuration | Application | Immutable catalog of descriptions, routes, validators, capability settings and handler keys |
| One live request | Runtime driver | Pure exchange value, pending operation, progress and optional subscription filter. A listener stays live until closed |
| One transport | Transport adapter | Framing, writer, bounded queues and live request routing. Never a source of negotiated capabilities |
| Retry on any node | Continuation adapter | Protected, expiring state or an opaque reference to shared state |
| Background work | Tasks backend | Durable job, ownership, revision, inputs, outcome and retention independent of the original connection |

~~~mermaid
flowchart TD
  A[Application declarations] --> B[Pure catalog compiler]
  B --> C[Immutable catalog]
  T[Stdio or HTTP adapter] -->|message and trusted context| D[Runtime driver]
  D -->|start or event| K[Pure exchange reducer]
  C --> K
  K -->|new state and ordered commands| D
  D -->|reply or notification| T
  D -->|execute operation| P[Handlers, policy, stores, event sources]
  P -->|outcome or event| D
~~~

Arrows show data flow. At compile time the shell depends on the core. The core never imports the shell. A handler can perform I/O, but it receives no connection and cannot frame a response.

## Module boundaries

| Proposed namespace | Owns | Dependency rule |
| --- | --- | --- |
| `Mcp.Wire` | UTF-8 JSON codec, JSON-RPC envelope, method-specific decoding and encoding, metadata, errors | Data and pure codecs only |
| `Mcp.Core` | Catalog, context, exchange lifecycle, event and command types, shared result checks | Wire and pure values only |
| `Mcp.Features` | Discovery, tools, resources and templates, prompts, completion, pagination, caching, elicitation, progress and subscriptions | Pure functions using core contracts |
| `Mcp.Extensions.{Tasks,Skills,Apps}` | Extension descriptors, validators and pure decisions | Same contracts as features. No transport or storage imports |
| `Mcp.Server` | Author-facing declarations, handler behaviours, typed result constructors, assembly of the catalog | Maps user modules to handler keys and definitions |
| `Mcp.Runtime` | Driver, supervision, handler invocation, timers, policy, continuation and persistence adapters | Interprets commands, feeds typed events back |
| `Mcp.Transport.{Stdio,HTTP}` | Pure framing and binding rules beside thin I/O adapters | Calls runtime. Plug, sockets and devices stay here |

Use ordinary structs, functions, typespecs and behaviours first. A future DSL should compile to the same data. The catalog compiler takes descriptors as arguments so the core never needs a list of concrete extensions. Keep the executable handler table in the shell. Only trusted, pure protocol implementations may participate in reduction.

### Minimal Sans-I/O contract

Illustrative signatures, with the immutable catalog passed explicitly to both functions.

~~~elixir
@type transition :: {Exchange.t(), [Command.t()]}
@spec start(Catalog.t(), Context.t(), Wire.Message.t()) :: transition()
@spec step(Catalog.t(), Exchange.t(), Event.t()) :: transition()
~~~

- Context holds verified identity and grants separately from peer-supplied metadata. Pass only the necessary subset to handlers. No PID, socket, bearer token, process dictionary, wall clock or global registry in the reducer.
- Commands are data. Examples include `{:invoke, ref, handler_key, args}`, `{:seal, ref, continuation}`, `{:subscribe, ref, filter}`, `{:reply, result}`, `{:notify, message}` and `{:stop_work, ref}`. A reply is a logical message. The binding selects its wire representation.
- Use exchange-local sequence numbers for operation refs. The driver tags completions with the live exchange identity and ref. Events include handler outcomes, store acknowledgments, progress, source events, deadlines and cancellation. Supply time and entropy through the shell when needed.
- The driver serializes events **per exchange**. A dependent action waits for a successful event from its prerequisite. For example, committing a task and replying with its ID belong to separate transitions. Every fallible operation has a failure event.
- A completed request emits one terminal response. Notifications and cancelled exchanges emit none. Discard stale completions and prevent writes after termination. Cleanup is idempotent. Cancellation cannot undo committed external effects.

### Example trace for a tool requiring approval

1. A direct `tools/call` arrives with ID 7. The driver authenticates it. The core validates the request, checks capabilities and asks the driver to invoke the authorized handler.
2. The handler returns an elicitation intent and resumable application data. The reducer requests protected state. Once sealed, it replies with `resultType: "input_required"`, keyed `inputRequests` and `requestState`. Exchange 7 ends.
3. ID 8 retries the original method, possibly on another node. Verify the state and new request independently, authorize again, validate `inputResponses` and invoke the resume handler. Return a complete result or another round. No process waits for a human.

## Protocol decisions shared by both bindings

1. **Validate in layers.** Check one JSON-RPC 2.0 message, request ID (string or integer), method, metadata and parameters. Distinguish requests from notifications. Keep untrusted keys as binaries, preserve arbitrary metadata and never create atoms from wire values. Separate protocol schema validation from a tool's application schema. Support JSON Schema 2020-12 by default, reject unsupported dialects clearly, bound validation work and disable remote reference fetching.
2. **Negotiate on each request.** Require `params._meta` entries `io.modelcontextprotocol/protocolVersion` and `io.modelcontextprotocol/clientCapabilities`. Treat `clientInfo` as optional display data. Discovery returns `supportedVersions: ["2026-07-28"]` and the capabilities of configured features. Include serverInfo in result metadata by default. Apply extension-specific settings to this request only.
3. **Authorize before executing.** Filter listings by verified grants and enforce access on direct lookup, invocation, retry and subscription delivery. Capability declarations never confer authority. Use the same definitions for discovery, listing, dispatch and output validation.
4. **Keep errors distinct.** Malformed calls and unknown tools are RPC errors. Tool argument validation failures inside a valid call and business failures yield tool results with `isError: true`. Validate structured outputs against declared output schemas. Sanitize unexpected handler crashes. Every successful RPC result carries a permitted `resultType`.
5. **Share [pagination](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/pagination) and [cache rules](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching).** Use deterministic ordering and opaque cursors bound to query and access scope. For cacheable results including discovery, lists and resource reads, default to `ttlMs: 0` and `cacheScope: "private"`. Keep scope consistent across pages. Require explicit review for public data.
6. **Restrict [multi-round trips](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr)** to `tools/call`, `resources/read` and `prompts/get`. Require input requests or state or both. Bind state to principal, method, salient arguments and expiry. Enforce single use in shared storage when required. For [elicitation](https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation), check form or URL support, handle decline and cancellation, keep secrets out of forms and verify identity on URL completion.
7. **Separate [progress](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress) and [subscriptions](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions).** Emit increasing progress only for the supplied token while active. For `subscriptions/listen`, register the authorized filter, acknowledge the accepted subset first, then release matching events. Tag each with `io.modelcontextprotocol/subscriptionId` using the listen request ID. Graceful server closure sends a completion. Client cancellation suppresses further output.

## Imperative shell and transport seams

Use the Plug request process or a supervised stdio worker as the exchange owner. Run potentially blocking handlers under a bounded `Task.Supervisor` with monitoring and configurable deadlines. Keep a separate capacity budget for listeners. Use bounded demand for event sources, stop slow streams on overflow and release monitors on exit. Never serialize the entire server through one GenServer.

- **[Stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)** uses newline-delimited messages, one serialized stdout writer and stderr diagnostics. Route `notifications/cancelled` by in-flight ID within the channel. Fence queued writes on cancellation. Drain or stop workers on EOF.
- **[Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)** uses one endpoint and a POST per message. Validate Origin, media types, version, `Mcp-Method`, applicable `Mcp-Name` and annotated `Mcp-Param-*` mirrors against the body before execution. Derive header rules from catalog data, including extension routes. Support encoded header values. Return 202 with no body for accepted notifications. Use JSON for single replies and SSE for streams. SSE disconnect cancels that exchange. Never index HTTP work globally by JSON-RPC ID.
- **[HTTP authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)** belongs at ingress. For protected servers expose protected resource metadata and challenges, validate tokens including audience and scopes, and never forward caller tokens to downstream APIs. Stdio gets its trust context from local configuration.
- **HTTP status is a binding decision.** Missing required metadata (`-32602`), header mismatch (`-32020`), missing capability (`-32021`, include `data.requiredCapabilities`) and unsupported version (`-32022`, include requested and supported) map to 400. Unknown method maps to 404 with `-32601`. Validate before committing SSE headers. Once streaming, deliver subsequent RPC failures in-band.

## Extensions as catalog contributions

Each descriptor contributes settings, dependencies, method schemas, accepted result variants, subscription filters, metadata and HTTP mirror sources as applicable. Reject conflicts and missing dependencies at startup. An extension cannot intercept arbitrary traffic. Keep discovery independent of whether this caller can use every advertised feature.

| Extension | Server contract | Shell responsibility |
| --- | --- | --- |
| [Tasks · 2026-07-28](https://github.com/modelcontextprotocol/ext-tasks/blob/09781e83a0ff0367b7df591ceb21ad9562d0e229/specification/2026-07-28/tasks.md) | `io.modelcontextprotocol/tasks` permits a server-selected `task` result only for `tools/call`. Otherwise run inline or return `-32021` if required. Add `tasks/get`, `tasks/update`, `tasks/cancel` and task filters for listeners. Mirror taskId in Mcp-Name on these three methods. | Commit an unguessable handle and recoverable work atomically before replying. Require immediate read visibility, authorization on every operation, retention enforcement and restart recovery. |
| [Skills · beta](https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx) | `io.modelcontextprotocol/skills` requires Resources. Provide `skills/list` and `skills/get` keyed by SKILL.md URI, including direct lookup of unlisted entries. Serve files via `resources/read`. Gate `resources/directory/read` on directoryRead. | Publish validated snapshots preserving frontmatter. Compute complete atomic manifests with sizes and SHA-256 from the exact served bytes, or explicitly declare dynamic resources. Constrain paths to authorized content. |
| [Apps · 2026-01-26](https://github.com/modelcontextprotocol/ext-apps/blob/28501ce9f6db6f3adf170915ebdbb2dac6915da3/specification/2026-01-26/apps.mdx) | Check `io.modelcontextprotocol/ui` and supported MIME types. Link tools via `_meta.ui.resourceUri` to `ui://` resources of type `text/html;profile=mcp-app`. Support visibility, CSP and permission metadata. | Serve assets through Resources and provide a useful text fallback. The host owns sandboxing and the UI bridge. Map older negotiation examples to July per-request capabilities. Never add a server handshake. |

**Tasks need their own reducer.** A BEAM Task process is only a worker. Persist transitions under revision checks. Working tasks may await input and resume through `tasks/update` with unique input keys. Polling returns a complete RPC result carrying task state and any final payload. A tool error still completes the task. Reserve failed for RPC errors. Cancellation acknowledges intent and can race with completion. Keep terminal states stable. Use task notifications through subscriptions, never ordinary progress for detached work. Make retried side effects idempotent or require application reconciliation.

## Implementation plan for agents

| Order | Ownership | Acceptance gate |
| --- | --- | --- |
| 1 | Contracts and fixtures | Agree on message, context, catalog, command, event and outcome types. Capture valid and invalid wire examples before writing adapters. |
| 2 | One end-to-end slice | Run discovery and one tool through a pure transcript, fake driver and stdio. Prove a direct call works before discovery and a second call cannot inherit capabilities. |
| 3 | Independent work after the slice | Separate owners for HTTP and auth, core features, and streaming and retries. Replay common transcripts across both transports. Test header rejection before handler invocation, interleaved streams, disconnect races and cross-node retries. |
| 4 | Extension modules | Build Skills and Apps against Resources. Build Tasks against the persistence contract. Test disabled and enabled combinations, manifest byte equality, fallback output and task recovery after a crash between commit and reply. |

Keep shared contracts under one owner. Each feature ships its descriptor, wire fixtures, pure transition tests and adapter tests. Enforce dependency direction in CI. Property-test deterministic replay, no output after cancellation, at most one terminal reply and no capability leakage. Run real subprocess and loopback HTTP tests in addition to in-memory traces.

### Source baseline

Use the [dated specification](https://modelcontextprotocol.io/specification/2026-07-28) for behavior and the [pinned schema directory](https://github.com/modelcontextprotocol/modelcontextprotocol/tree/b01915d4bbce59b39f65a36a89282f40e72921a4/schema/2026-07-28) for types, JSON Schema and examples. Check wire mappings against schema.ts and schema.json in CI. Keep behavioral rules handwritten and tested. The extension links above pin independent snapshots. Review upstream changes explicitly, especially Skills beta and the older Apps negotiation examples.
