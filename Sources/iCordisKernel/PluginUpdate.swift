import Foundation

/// A plugin value carries its typed configuration. The candidate must keep the same manifest.
public protocol ConfigurablePlugin: WilliamPlugin {
  /// Validate without changing live resources.
  func validateConfiguration() async throws
  /// Return true after applying the candidate in place. On false or error leave live state intact.
  func acceptConfiguration(_ candidate: Self) async throws -> Bool
}

extension ConfigurablePlugin {
  public func acceptConfiguration(_ candidate: Self) async throws -> Bool { false }
}

public enum KernelLifecycleError: Error, Equatable, Sendable {
  case recursiveMutation
  case incompatibleUpdate(PluginID)
  case cyclicReplacement(PluginID)
  case rollbackFailed(update: String, rollback: String)
}
