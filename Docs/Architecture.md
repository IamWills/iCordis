# Architecture

Dependency direction is `iCordisHTTP → iCordisAgent → iCordisKernel`. Plugins implement typed services; applications select a preset rather than constructing a second runtime outside the plugin graph.

## Kernel

`Plugin` (`WilliamPlugin`) is a Sendable value with a manifest and asynchronous `apply(to:)`. Missing required plugins/services keep a mount unresolved. Mounting providers reconciles waiting consumers. Unmounting providers disposes dependants and their effects. Optional dependencies do not block startup.

`ServiceKey<T>` binds a stable service ID to a Swift service type. Replacement providers form a reversible stack. Registrations, event subscriptions and child scopes are owned by an `EffectScope`; disposal is awaited, reversed and idempotent. Diagnostics expose snapshots of ownership, replacement depth, missing dependencies and lifecycle state.

Events support notification, serial/bail, parallel, transformation and around middleware. Plugins should use `PluginContext.provide`, `on` and `effect` so teardown owns every registration. Low-level registries are exposed for composition/testing; directly registering with them requires manual ownership.

Kernel mounts are in-process, precompiled Swift code. They are not a security boundary or an executable installer. The initial origin policy permits `builtIn` and `localDevelopment`. A dependency included from an open-source Swift package can be a built-in provider in its host binary.

## Lifecycle and configuration

The Swift kernel follows the lifecycle model of [@deepseek-ai/cordis 4.3.0](https://www.npmjs.com/package/@deepseek-ai/cordis/v/4.3.0). Each kernel serializes mount, unmount, reload, suspend, resume, update and shutdown. Read-only diagnostics may observe intermediate states. Keep lifecycle mutations in the host. Recursively awaiting a mutation from a lifecycle callback can deadlock a writer, so the kernel rejects same-transaction calls with `KernelLifecycleError.recursiveMutation`. Avoid starting detached work to bypass this check.

Declare captured dependencies in `requiredServices`. The kernel records the providers at activation. Replacing a service restarts its bound consumers and their dependants. Unmounting a hidden provider leaves consumers of the top provider running. A decorator that both requires and provides a service retains its underlying binding. Cyclic replacements are rejected. Optional lookups, direct registry writes and references held outside the plugin graph have no automatic refresh. Reacquire host references after a change.

### Owned work

Inside `apply(to:)`, give background work a label and a cancellation point.

```swift
try await context.task(label: "watch") {
  for await change in changes {
    guard !Task.isCancelled else { break }
    await handle(change)
  }
}
```

Unload stops accepting new work, cancels and joins managed tasks, waits for in-flight `acquireEffect` operations and releases effects in reverse order. A late acquisition immediately runs its disposer and throws `EffectScopeError.inactive`. Cleanup errors are reported after teardown. Tasks must cooperate with cancellation and acquisitions must finish. Never wait on the owning scope's disposal from its own work. Diagnostics include `runningTasks` and `pendingAcquisitions` for each scope.

### Typed updates

Use a plugin value as the candidate configuration.

```swift
struct GreetingPlugin: ConfigurablePlugin {
  static let manifest = PluginManifest(
    id: PluginID("example.greeting"), name: "Greeting", version: SemanticVersion(1),
    providedServices: [greeting.id])
  let text: String
  enum ValidationError: Error { case empty }
  func validateConfiguration() async throws {
    if text.isEmpty { throw ValidationError.empty }
  }
  func apply(to context: PluginContext) async throws {
    try await context.provide(Greeting(text: text), as: greeting)
  }
}

try await kernel.mount(GreetingPlugin(text: "Hello"))
try await kernel.update(GreetingPlugin(text: "Welcome"))
```

This example uses the greeting service and key from the README in a fresh kernel. Candidates must keep the same concrete plugin type and manifest. Validation runs before disturbing an active instance. By default the kernel restarts the plugin and attempts to restore the previous value if startup fails. A plugin may implement `acceptConfiguration(_:)` to update shared live state and return true without restarting. Keep the same runtime references in the candidate and leave current state intact on false or error. Suspended and unresolved plugins defer validation until activation. Direct writes to `ConfigurationStore` remain independent of this API.

## Agent services and plugins

| Service | Default plugin or integration |
| --- | --- |
| `model` | DefaultModelProviderPlugin, LocalModelProviderPlugin, HostedResponsesModelPlugin |
| `agent-loop` | StandardAgentLoopPlugin; replace with MinimalAgentLoopPlugin or your implementation |
| `tools.catalog`, `tools.discovery`, `tools.registry`, `tools.execution`, `william.tool-providers` | ToolRuntimePlugin + ToolProviderPlugin contributions |
| `session` | LocalSessionPlugin or SessionProviderPlugin |
| `memory`, `mcp`, `skills` | MemoryProviderPlugin, MCPProviderPlugin, SkillProviderPlugin using host implementations |
| `agent.completion`, `agent.progress` | AgentCompletionPlugin; each service may be replaced separately |
| `icordis.transcript-copy` | NeutralTranscriptCopyPlugin, WilliamTranscriptCopyPlugin, or `ServiceProviderPlugin` with `AgentCopyService` |
| `icordis.reasoning-presentation` | TypedReasoningPresentationPlugin or WilliamReasoningTranscriptPlugin |
| `agent.continuation` | Optional ContinuationProviderPlugin; defaults to declining further work when user input is required |
| `william.agent.execution-budget` | Optional AgentExecutionBudgetPlugin; each run gets its own turn and tool-call counter |
| `icordis.agent-plugins` | Optional AgentPluginsBridgePlugin; loads Agent Plugins 1.0 packages into skill and MCP descriptors |
| `context`, `system-prompt`, `observability` | RuntimeCompositionPlugin or individual provider plugins |
| `permission`, `sandbox` | StandardPermissionPlugin or host policy |
| `approval`, `transaction` | SafeApprovalPlugin or explicit host implementation |
| `tools.script-bridge` | Optional host service; no script executor or loopback server ships in the SDK |

The StandardAgentLoopPlugin owns StandardAgentRuntime and shuts down its running tasks on disposal. The actual AgentLoop, request shaper, context compression, stream reducers, completion parser, and execution ledger were moved from William rather than replaced by a demonstration loop.

Default provider constructors accept host protocols (`AgentBuiltinToolProviding`, `AgentInstructionSkillProviding`, `AgentRegisteredAppProviding`, `AgentLocalAppInteracting`) or typed service closures. A service registration is not proof of an OS entitlement or user authorization.

Tool execution uses `tools/pre-execute`, `tools/execute`, and `tools/post-execute`. The portable ToolRuntimePlugin refuses `askUser` unless `providersHandleApproval` is explicitly enabled by a host whose providers enforce that interaction themselves. A host must never turn that flag on for unattended or untrusted tools.

## Session and prompts

RuntimeSessionEventLog is an append-only event log with trajectory, replay and fork operations. It is separate from transient EventBus events and from application-specific conversation persistence. SessionRepositoryProtocol is implemented by the host.

Prompt resources ship in the package. PromptStore supports an explicit bundle and development prompt directories. The compatibility prompts and data models preserve William's behavior; hosts can supply their own system prompts. No provider URL or API key is configured by default.

`AgentConfiguration.maxIterations` and `maxToolCalls` are legacy compatibility fields. Mount `AgentExecutionBudgetPlugin` to enforce per-run model-turn and tool-call limits; exhaustion finishes the run as incomplete. Hosts needing monetary budgets must still enforce them in their model/tool providers. Per-tool timeout and cancellation are enforced independently.

## Release strategy

0.x releases may refine public contracts. Keep the kernel independent of domain types. Prefer adding provider plugins over branches in the core loop. Put heavyweight inference engines and process execution integrations in separate packages rather than making all hosts resolve them.
