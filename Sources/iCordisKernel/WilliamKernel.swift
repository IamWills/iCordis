import Foundation

public actor WilliamKernel {
  public nonisolated let services: ServiceRegistry
  public nonisolated let events: EventBus
  public nonisolated let configuration: ConfigurationStore
  public nonisolated let plugins: PluginRegistry
  public nonisolated let applicationScope: WilliamScope

  private struct MountedPlugin: Sendable {
    var plugin: any WilliamPlugin
    var bindings: [ServiceID: PluginID] = [:]
    let manifest: PluginManifest
    var scope: WilliamScope?
    var state: KernelPluginState
    /// The default conflict policy this plugin's `provide` calls inherit.
    /// `.replace` means it was mounted as a reversible slot replacement.
    var conflictPolicy: ServiceConflictPolicy = .reject
  }

  private var mounted: [PluginID: MountedPlugin] = [:]

  public init(
    services: ServiceRegistry = ServiceRegistry(),
    events: EventBus = EventBus(),
    configuration: ConfigurationStore = ConfigurationStore(),
    plugins: PluginRegistry = PluginRegistry(),
    applicationScope: WilliamScope = WilliamScope(kind: .application)
  ) {
    self.services = services
    self.events = events
    self.configuration = configuration
    self.plugins = plugins
    self.applicationScope = applicationScope
  }

  // Actor methods can interleave at every await. Keep a single writer across the
  // entire transaction, while leaving diagnostics and service resolution available.
  @TaskLocal private static var transaction: UUID?
  private var owner: UUID?
  private var cleanupFailures: [String] = []
  private var waiters: [CheckedContinuation<Void, Never>] = []

  private func serialized<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
    if let scope = EffectScope.executingScope,
      scope == applicationScope.effects.id || mounted.values.contains(where: { $0.scope?.effects.id == scope })
    {
      throw KernelLifecycleError.recursiveMutation
    }
    if let owner {
      guard Self.transaction != owner else { throw KernelLifecycleError.recursiveMutation }
      await withCheckedContinuation { waiters.append($0) }
    }
    let token = UUID()
    owner = token
    defer {
      cleanupFailures.removeAll()
      if waiters.isEmpty { owner = nil }
      else { waiters.removeFirst().resume() }
    }
    let result = try await Self.$transaction.withValue(token) { try await operation() }
    if !cleanupFailures.isEmpty { throw EffectScopeError.cleanupFailed(cleanupFailures) }
    return result
  }

  /// Mounts a plugin. `conflictPolicy` is the default policy its `provide`
  /// calls inherit: pass `.replace` to mount it as a reversible replacement of
  /// whatever slots it provides — unmounting it later reveals the previous
  /// provider. This is how any capability slot is swapped at runtime.
  @discardableResult
  public
    func mount(
      _ plugin: any WilliamPlugin,
      conflictPolicy: ServiceConflictPolicy = .reject
    ) async throws -> PluginRegistrySnapshot
  {
    try await serialized { try await self.mountPlugin(plugin, conflictPolicy: conflictPolicy) }
  }

  private func mountPlugin(
    _ plugin: any WilliamPlugin, conflictPolicy: ServiceConflictPolicy
  ) async throws -> PluginRegistrySnapshot {
    let manifest = plugin.manifest
    try validate(manifest)
    guard mounted[manifest.id] == nil else {
      throw PluginContractError.duplicatePlugin(manifest.id)
    }

    try await plugins.discover(manifest)
    mounted[manifest.id] = MountedPlugin(
      plugin: plugin,
      manifest: manifest,
      scope: nil,
      state: .discovered,
      conflictPolicy: conflictPolicy
    )
    await transition(manifest.id, to: .discovered)
    await transition(manifest.id, to: .validating)
    await transition(manifest.id, to: .validated)
    try await reconcile(primaryPluginID: manifest.id)
    return try await plugins.snapshot(for: manifest.id)
  }

  @discardableResult
  public
    func unmount(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot
  {
    try await serialized { try await self.unmountPlugin(pluginID) }
  }

  private func unmountPlugin(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot {
    guard mounted[pluginID] != nil else {
      throw PluginContractError.pluginNotMounted(pluginID)
    }
    await deactivateDependants(of: pluginID, visited: [])
    await deactivate(pluginID, finalState: .unloaded)
    mounted.removeValue(forKey: pluginID)
    try await reconcile(primaryPluginID: nil)
    return try await plugins.snapshot(for: pluginID)
  }

  @discardableResult
  public
    func reload(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot
  {
    try await serialized {
      do { return try await self.reloadPlugin(pluginID) }
      catch {
        // A failed replacement may have exposed a working fallback.
        try await self.reconcile(primaryPluginID: nil)
        throw error
      }
    }
  }

  private func reloadPlugin(
    _ pluginID: PluginID, validated: Bool = false
  ) async throws -> PluginRegistrySnapshot {
    guard mounted[pluginID] != nil else {
      throw PluginContractError.pluginNotMounted(pluginID)
    }
    await deactivateDependants(of: pluginID, visited: [])
    await deactivate(pluginID, finalState: .unresolved)
    await transition(pluginID, to: .validated)
    if let record = mounted[pluginID] {
      let missing = await missingRequirements(for: record.manifest)
      if missing.plugins.isEmpty && missing.services.isEmpty {
        try await activate(pluginID, validated: validated)
      }
    }
    try await reconcile(primaryPluginID: pluginID)
    return try await plugins.snapshot(for: pluginID)
  }

  @discardableResult
  public
    func suspend(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot
  {
    try await serialized { try await self.suspendPlugin(pluginID) }
  }

  private func suspendPlugin(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot {
    guard mounted[pluginID] != nil else {
      throw PluginContractError.pluginNotMounted(pluginID)
    }
    await deactivateDependants(of: pluginID, visited: [])
    await transition(pluginID, to: .suspending)
    await deactivate(pluginID, finalState: .suspended)
    try await reconcile(primaryPluginID: nil)
    return try await plugins.snapshot(for: pluginID)
  }

  @discardableResult
  public
    func resume(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot
  {
    try await serialized { try await self.resumePlugin(pluginID) }
  }

  private func resumePlugin(_ pluginID: PluginID) async throws -> PluginRegistrySnapshot {
    guard let record = mounted[pluginID], record.state == .suspended else {
      throw PluginContractError.pluginNotMounted(pluginID)
    }
    await transition(pluginID, to: .validated)
    try await reconcile(primaryPluginID: pluginID)
    return try await plugins.snapshot(for: pluginID)
  }

  /// Submit a new typed configuration. Restart by default, restoring the previous
  /// plugin on startup failure. Inactive plugins retain the candidate until activation.
  @discardableResult
  public func update<P: ConfigurablePlugin>(_ candidate: P) async throws -> PluginRegistrySnapshot {
    try await serialized {
      let id = candidate.manifest.id
      guard let record = self.mounted[id] else { throw PluginContractError.pluginNotMounted(id) }
      guard let current = record.plugin as? P, record.manifest == candidate.manifest else {
        throw KernelLifecycleError.incompatibleUpdate(id)
      }
      if record.state == .active {
        try await candidate.validateConfiguration()
        await self.transition(id, to: .updating)
        do {
          if try await current.acceptConfiguration(candidate) {
            self.mounted[id]?.plugin = candidate
            await self.transition(id, to: .active)
            return try await self.plugins.snapshot(for: id)
          }
        } catch {
          await self.transition(id, to: .active, error: error.localizedDescription)
          throw error
        }
      }
      self.mounted[id]?.plugin = candidate
      if record.state == .suspended || record.state == .unresolved {
        return try await self.plugins.snapshot(for: id)
      }
      do {
        return try await self.reloadPlugin(id, validated: record.state == .active)
      } catch {
        let failure = error
        self.mounted[id]?.plugin = current
        if record.state == .active {
          do { _ = try await self.reloadPlugin(id) }
          catch {
            throw KernelLifecycleError.rollbackFailed(
              update: failure.localizedDescription, rollback: error.localizedDescription)
          }
        }
        throw failure
      }
    }
  }

  public func shutdown() async throws {
    try await serialized { try await self.shutdownPlugins() }
  }

  private func shutdownPlugins() async throws {
    let ids = mounted.keys.sorted { $0.rawValue > $1.rawValue }
    for pluginID in ids where mounted[pluginID] != nil {
      await deactivateDependants(of: pluginID, visited: [])
      await deactivate(pluginID, finalState: .unloaded)
      mounted[pluginID] = nil
    }
    do { try await applicationScope.dispose() }
    catch { cleanupFailures.append("application scope: \(error.localizedDescription)") }
  }

  public func diagnostics() async -> KernelDiagnosticsSnapshot {
    async let pluginSnapshots = plugins.snapshots()
    async let serviceSnapshots = services.snapshots()
    async let eventSnapshots = events.snapshots()
    async let scopeSnapshot = applicationScope.snapshot()
    var pluginScopeSnapshots: [WilliamScopeSnapshot] = []
    for scope in mounted.values.compactMap(\.scope) {
      pluginScopeSnapshots.append(await scope.snapshot())
    }
    pluginScopeSnapshots.sort { $0.id.description < $1.id.description }
    return await KernelDiagnosticsSnapshot(
      plugins: pluginSnapshots,
      services: serviceSnapshots,
      eventHandlers: eventSnapshots,
      applicationScope: scopeSnapshot,
      pluginScopes: pluginScopeSnapshots
    )
  }

  private func validate(_ manifest: PluginManifest) throws {
    let trimmedID = manifest.id.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedID.isEmpty, trimmedID == manifest.id.rawValue else {
      throw PluginContractError.invalidManifest(
        pluginID: manifest.id, reason: "id must be non-empty and trimmed")
    }
    guard !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PluginContractError.invalidManifest(
        pluginID: manifest.id, reason: "name must be non-empty")
    }
    let requiredPluginIDs = Set(manifest.dependencies.map(\.id))
    let optionalPluginIDs = Set(manifest.optionalDependencies.map(\.id))
    guard requiredPluginIDs.isDisjoint(with: optionalPluginIDs) else {
      throw PluginContractError.invalidManifest(
        pluginID: manifest.id,
        reason: "a plugin dependency cannot be both required and optional"
      )
    }
    guard manifest.requiredServices.isDisjoint(with: manifest.optionalServices) else {
      throw PluginContractError.invalidManifest(
        pluginID: manifest.id,
        reason: "a service dependency cannot be both required and optional"
      )
    }
    guard manifest.supportedPlatforms.contains(.current) else {
      throw PluginContractError.unsupportedPlatform(pluginID: manifest.id, platform: .current)
    }
    guard manifest.origin == .builtIn || manifest.origin == .localDevelopment else {
      throw PluginContractError.invalidManifest(
        pluginID: manifest.id,
        reason: "Phase 1 supports built-in and local-development plugins only"
      )
    }
  }

  private func reconcile(primaryPluginID: PluginID?) async throws {
    var madeProgress = true
    while madeProgress {
      madeProgress = false
      let candidates = mounted.keys.sorted { $0.rawValue < $1.rawValue }
      for pluginID in candidates {
        guard let record = mounted[pluginID],
          record.state == .validated || record.state == .unresolved
        else {
          continue
        }
        let missing = await missingRequirements(for: record.manifest)
        if !missing.plugins.isEmpty || !missing.services.isEmpty {
          await transition(
            pluginID,
            to: .unresolved,
            missingPlugins: missing.plugins,
            missingServices: missing.services
          )
          continue
        }
        do {
          try await activate(pluginID)
          madeProgress = true
        } catch {
          if pluginID == primaryPluginID {
            throw error
          }
        }
      }
    }
  }

  private func missingRequirements(
    for manifest: PluginManifest
  ) async -> (plugins: Set<PluginID>, services: Set<ServiceID>) {
    var missingPlugins: Set<PluginID> = []
    for dependency in manifest.dependencies {
      guard let provider = mounted[dependency.id],
        provider.state == .active,
        dependency.version.accepts(provider.manifest.version)
      else {
        missingPlugins.insert(dependency.id)
        continue
      }
    }
    var missingServices: Set<ServiceID> = []
    for serviceID in manifest.requiredServices where await !services.contains(serviceID) {
      missingServices.insert(serviceID)
    }
    return (missingPlugins, missingServices)
  }

  private func activate(_ pluginID: PluginID, validated: Bool = false) async throws {
    guard var record = mounted[pluginID] else {
      throw PluginContractError.pluginNotMounted(pluginID)
    }
    record.bindings = [:]
    for service in record.manifest.requiredServices {
      record.bindings[service] = await services.currentProvider(for: service)
    }
    // Decorators retain their underlying provider when a new layer is stacked.
    let changed = mounted.values.filter { consumer in
      consumer.state == .active && consumer.manifest.id != pluginID
        && consumer.bindings.contains { service, provider in
          provider != pluginID && record.manifest.providedServices.contains(service)
            && !consumer.manifest.providedServices.contains(service)
        }
    }.map { $0.manifest.id }.sorted { $0.rawValue < $1.rawValue }
    let scope = WilliamScope(kind: .plugin, parentID: applicationScope.id)
    record.scope = scope
    record.state = .loading
    mounted[pluginID] = record
    await transition(pluginID, to: .loading)

    let context = PluginContext(
      pluginID: pluginID,
      declaredServices: record.manifest.providedServices,
      scope: scope,
      services: services,
      events: events,
      configuration: configuration,
      defaultConflictPolicy: record.conflictPolicy
    )
    do {
      record.state = .applying
      mounted[pluginID] = record
      await transition(pluginID, to: .applying)
      if !validated {
        try await (record.plugin as? any ConfigurablePlugin)?.validateConfiguration()
      }
      try await record.plugin.apply(to: context)
      for serviceID in record.manifest.providedServices {
        guard await services.currentProvider(for: serviceID) == pluginID else {
          throw PluginContractError.advertisedServiceMissing(
            pluginID: pluginID,
            serviceID: serviceID
          )
        }
      }
      try checkReplacement(record, consumers: changed)
      record.state = .active
      mounted[pluginID] = record
      await transition(pluginID, to: .active)
    } catch {
      try? await scope.dispose()
      record.scope = nil
      record.state = .failed
      mounted[pluginID] = record
      await transition(pluginID, to: .failed, error: error.localizedDescription)
      throw error
    }
    for id in changed where mounted[id]?.state == .active {
      await deactivateDependants(of: id, visited: [])
      await deactivate(id, finalState: .unresolved)
    }
  }

  // Reject a replacement that relies on a consumer it would have to restart.
  private func checkReplacement(_ record: MountedPlugin, consumers: [PluginID]) throws {
    guard !consumers.isEmpty else { return }
    var pending = Array(record.bindings.values) + record.manifest.dependencies.map(\.id)
    var seen = Set<PluginID>()
    while let id = pending.popLast() {
      guard seen.insert(id).inserted, let dependency = mounted[id] else { continue }
      if consumers.contains(id) { throw KernelLifecycleError.cyclicReplacement(record.manifest.id) }
      pending += dependency.bindings.values
      pending += dependency.manifest.dependencies.map(\.id)
    }
  }

  private func deactivateDependants(
    of providerID: PluginID,
    visited: Set<PluginID>
  ) async {
    guard !visited.contains(providerID), mounted[providerID] != nil else { return }
    let nextVisited = visited.union([providerID])
    let dependantIDs = mounted.values
      .filter { candidate in
        candidate.state == .active
          && candidate.manifest.id != providerID
          && (candidate.manifest.dependencies.contains { $0.id == providerID }
            || candidate.bindings.values.contains(providerID))
      }
      .map { $0.manifest.id }
      .sorted { $0.rawValue < $1.rawValue }

    for dependantID in dependantIDs where mounted[dependantID]?.state == .active {
      await deactivateDependants(of: dependantID, visited: nextVisited)
      await deactivate(dependantID, finalState: .unresolved)
    }
  }

  private func deactivate(_ pluginID: PluginID, finalState: KernelPluginState) async {
    guard var record = mounted[pluginID] else { return }
    var failure: String?
    if let scope = record.scope {
      await transition(pluginID, to: .disposing)
      do {
        try await scope.dispose()
      } catch {
        // Finish the graph transition even when one disposer fails.
        failure = error.localizedDescription
        cleanupFailures.append("\(pluginID): \(error.localizedDescription)")
      }
    }
    record.bindings.removeAll()
    record.scope = nil
    record.state = finalState
    mounted[pluginID] = record
    let missing =
      finalState == .unresolved
      ? await missingRequirements(for: record.manifest)
      : (plugins: Set<PluginID>(), services: Set<ServiceID>())
    await transition(
      pluginID,
      to: finalState,
      missingPlugins: missing.plugins,
      missingServices: missing.services,
      error: failure
    )
  }

  private func transition(
    _ pluginID: PluginID,
    to state: KernelPluginState,
    missingPlugins: Set<PluginID> = [],
    missingServices: Set<ServiceID> = [],
    error: String? = nil
  ) async {
    if var record = mounted[pluginID] {
      record.state = state
      mounted[pluginID] = record
    }
    try? await plugins.update(
      pluginID,
      state: state,
      missingPlugins: missingPlugins,
      missingServices: missingServices,
      error: error
    )
    let observation = PluginLifecycleObservation(
      eventID: UUID(),
      pluginID: pluginID,
      state: state,
      timestamp: .now,
      missingPlugins: missingPlugins,
      missingServices: missingServices,
      error: error
    )
    try? await events.emit(KernelEvents.pluginLifecycle, payload: observation)
  }
}
