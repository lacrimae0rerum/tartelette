import Foundation

/// A Linux VM that Tartelette creates from the catalog's Ubuntu image and then provisions with a
/// recipe run through the Tart Guest Agent (`TemplateScripts.provision`).
public enum LinuxTemplate: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
  /// Docker Engine with Buildx and Compose.
  case docker
  /// A single-node k3s Kubernetes cluster.
  case k3s

  public var id: String { rawValue }

  /// Every template starts from Cirrus Labs' Ubuntu server image, which ships the guest agent.
  public static let baseImageReference = "ghcr.io/cirruslabs/ubuntu:latest"

  public var displayName: String {
    switch self {
    case .docker: "Docker"
    case .k3s: "k3s"
    }
  }
}
