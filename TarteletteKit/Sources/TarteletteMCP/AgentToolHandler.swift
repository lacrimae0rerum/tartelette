import Foundation
import MCP
import TarteletteAgents

/// What `list_vms` returns: structured content has to be a JSON object, so the list is wrapped.
struct AgentVMList: Codable, Sendable, Equatable {
  var vms: [AgentVMSummary]
}

/// Runs `tools/call` requests: checks the arguments, calls the toolbox and returns its result as
/// compact JSON with sorted keys.
///
/// Failures the agent can act on (refusals by the user's settings, tool errors, unreadable
/// settings, a missing Tart, invalid arguments) come back as tool results with `isError` set and
/// the message as text, so the agent reads them; only an unknown tool is a protocol error.
///
/// Every call to a known tool lands in the agent audit log exactly once: the toolbox records the
/// calls that reach it, and the handler records the ones that fail before that — invalid
/// arguments, or a toolbox that couldn't be built (e.g. Tart missing) — with the client's name,
/// the tool and a fixed failure category only. Arguments are never recorded: they failed validation,
/// so they can't be trusted and may hold secrets. An unknown tool is a protocol error, not a
/// tool call, so it isn't recorded.
public struct AgentToolHandler: Sendable {
  /// Builds the toolbox for one call. Throwing (e.g. `AgentToolError.tartNotFound`) fails the call.
  public typealias ToolboxFactory = @Sendable () throws -> any AgentToolProviding

  let makeToolbox: ToolboxFactory
  /// The agent audit log for calls that fail before their toolbox exists; nil records nothing.
  let auditLogFile: URL?
  /// The agent client's name, recorded with pre-toolbox failures.
  let clientName: String?

  public init(
    makeToolbox: @escaping ToolboxFactory,
    auditLogFile: URL? = nil,
    clientName: String? = nil
  ) {
    self.makeToolbox = makeToolbox
    self.auditLogFile = auditLogFile
    self.clientName = clientName
  }

  /// Runs one tool call.
  ///
  /// - Parameter progress: Receives `create_sandbox`'s clone progress in 0...1.
  /// - Throws: `MCPError.invalidParams` for a tool that doesn't exist, `CancellationError` when
  ///   the call was cancelled.
  public func call(
    _ name: String,
    arguments: [String: Value]?,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws -> CallTool.Result {
    guard let tool = AgentTool(rawValue: name) else { throw MCPError.invalidParams("Unknown tool: \(name)") }
    let checkedArguments: AgentToolArguments
    let toolbox: any AgentToolProviding
    do {
      checkedArguments = try AgentToolArguments(arguments, for: AgentToolCatalog.definition(for: tool))
      toolbox = try makeToolbox()
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      // Validation errors may quote arbitrary argument names. Never log the raw error.
      recordPreToolboxFailure(of: tool, error)
      return failureResult(error)
    }
    do {
      return try Self.result(try await run(tool, checkedArguments, on: toolbox, progress: progress))
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      // The call reached the toolbox, which records its outcome itself; recording here too would
      // duplicate the entry.
      return failureResult(error)
    }
  }

  private func failureResult(_ error: any Error) -> CallTool.Result {
    CallTool.Result(
      content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
  }

  /// One `failed` entry for a call that never reached the toolbox. Like the toolbox's own
  /// recording, a log that can't be written doesn't change the call's result.
  private func recordPreToolboxFailure(of tool: AgentTool, _ error: any Error) {
    guard let auditLogFile else { return }
    let detail = error as? AgentToolError == .tartNotFound
      ? AgentToolError.tartNotFound.localizedDescription : "Request rejected before execution"
    try? AgentAuditLog(file: auditLogFile).record(
      AgentAuditEntry(client: clientName, tool: tool.rawValue, outcome: .failed, detail: detail))
  }

  private func run(
    _ tool: AgentTool,
    _ arguments: AgentToolArguments,
    on toolbox: any AgentToolProviding,
    progress: (@Sendable (Double) -> Void)?
  ) async throws -> any Encodable {
    switch tool {
    case .listVMs:
      return AgentVMList(vms: try await toolbox.listVMs())
    case .vmInfo:
      return try await toolbox.vmInfo(name: try arguments.requiredString("name"))
    case .startVM:
      return try await toolbox.startVM(
        name: try arguments.requiredString("name"), wait: arguments.boolean("wait") ?? false,
        timeout: arguments.integer("timeout_seconds"))
    case .stopVM:
      return try await toolbox.stopVM(
        name: try arguments.requiredString("name"), force: arguments.boolean("force") ?? false,
        timeout: arguments.integer("timeout_seconds"))
    case .createSandbox:
      return try await toolbox.createSandbox(
        from: try arguments.requiredString("template"), name: arguments.string("name"),
        start: arguments.boolean("start") ?? false, progress: progress)
    case .deleteVM:
      return try await toolbox.deleteVM(name: try arguments.requiredString("name"))
    case .exec:
      return try await toolbox.exec(
        name: try arguments.requiredString("name"), command: try arguments.requiredString("command"),
        standardInput: arguments.string("stdin"), timeout: arguments.integer("timeout_seconds"))
    case .readFile:
      return try await toolbox.readFile(
        name: try arguments.requiredString("name"), path: try arguments.requiredString("path"),
        offset: arguments.integer("offset") ?? 0, length: arguments.integer("length"))
    case .writeFile:
      return try await toolbox.writeFile(
        name: try arguments.requiredString("name"), path: try arguments.requiredString("path"),
        content: try arguments.requiredString("content"),
        encoding: arguments.string("encoding").flatMap(AgentFileEncoding.init(rawValue:)) ?? .utf8,
        createDirectories: arguments.boolean("create_directories") ?? true)
    }
  }

  /// The value as compact, key-sorted JSON text, and as structured content when the SDK can pass
  /// it on unchanged: it re-decodes results, turning strings shaped like data URLs (`data:…,…`)
  /// into bytes, so a result holding such a string is sent as text only.
  static func result(_ value: any Encodable) throws -> CallTool.Result {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    let decoded = try JSONDecoder().decode(Value.self, from: data)
    // `.none`, not `nil`: `Value` is ExpressibleByNilLiteral, so `nil` would become `Value.null`.
    let structured: Value? = decoded.containsData ? .none : .some(decoded)
    return CallTool.Result(
      content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)],
      structuredContent: structured,
      isError: false)
  }
}

extension Value {
  /// Whether the value is, or holds, `.data`.
  fileprivate var containsData: Bool {
    switch self {
    case .data: true
    case .array(let values): values.contains { $0.containsData }
    case .object(let values): values.values.contains { $0.containsData }
    default: false
    }
  }
}
