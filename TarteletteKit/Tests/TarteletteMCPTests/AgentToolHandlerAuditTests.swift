import Foundation
import MCP
import Testing

@testable import TarteletteAgents
@testable import TarteletteMCP

/// FIX-04 · the published guarantee says every call is recorded, but calls that fail before the
/// toolbox (invalid arguments, a missing Tart) never reach the toolbox's own recording.
@Suite("Agent tool handler: pre-toolbox failures in the audit log")
struct AgentToolHandlerAuditTests {
  private func logFile() throws -> (url: URL, cleanUp: () -> Void) {
    let directory = try TemporaryDirectory()
    return (directory.url.appendingPathComponent("agents.log"), { directory.remove() })
  }

  @Test func recordsACallWhoseToolboxCantBeBuilt() async throws {
    let (log, cleanUp) = try logFile()
    defer { cleanUp() }
    let handler = AgentToolHandler(makeToolbox: { throw AgentToolError.tartNotFound }, auditLogFile: log)

    let result = try await handler.call("list_vms", arguments: nil)

    #expect(result.isError == true)
    let entries = AgentAuditLog(file: log).recent(limit: 10)
    #expect(entries.count == 1)
    #expect(entries[0].tool == "list_vms")
    #expect(entries[0].outcome == .failed)
    #expect(entries[0].vm == nil)
    #expect(entries[0].client == nil)
    #expect(entries[0].detail == AgentToolError.tartNotFound.localizedDescription)
  }

  @Test func recordsInvalidArgumentsWithoutSavingThem() async throws {
    let (log, cleanUp) = try logFile()
    defer { cleanUp() }
    let toolbox = FakeToolbox()
    let handler = AgentToolHandler(makeToolbox: { toolbox }, auditLogFile: log)

    let result = try await handler.call(
      "exec", arguments: ["name": "dev", "command": 42, "stdin": "hunter2-secret"])

    #expect(result.isError == true)
    #expect(toolbox.calls.isEmpty)
    let entries = AgentAuditLog(file: log).recent(limit: 10)
    #expect(entries.count == 1)
    #expect(entries[0].tool == "exec")
    #expect(entries[0].outcome == .failed)
    #expect(entries[0].vm == nil)
    let recorded = try String(contentsOf: log, encoding: .utf8)
    #expect(!recorded.contains("hunter2-secret"))
    _ = try await handler.call("list_vms", arguments: ["private-argument-name": true])
    let updated = try String(contentsOf: log, encoding: .utf8)
    #expect(!updated.contains("private-argument-name"))
    #expect(AgentAuditLog(file: log).recent(limit: 10).count == 2)
  }

  @Test func doesNotRecordAgainWhatTheToolboxAlreadyRecords() async throws {
    let (log, cleanUp) = try logFile()
    defer { cleanUp() }
    let handler = AgentToolHandler(
      makeToolbox: { FakeToolbox(error: AgentToolError.tartNotFound) }, auditLogFile: log)

    let result = try await handler.call("vm_info", arguments: ["name": "dev"])

    #expect(result.isError == true)
    #expect(AgentAuditLog(file: log).recent(limit: 10).isEmpty)
  }

  @Test func doesNotRecordUnknownTools() async throws {
    let (log, cleanUp) = try logFile()
    defer { cleanUp() }
    let handler = AgentToolHandler(makeToolbox: { FakeToolbox() }, auditLogFile: log)

    await #expect(throws: MCPError.self) { try await handler.call("no_such_tool", arguments: nil) }

    #expect(AgentAuditLog(file: log).recent(limit: 10).isEmpty)
  }

  @Test func recordsTheClientNameOfAFailingCall() async throws {
    let (log, cleanUp) = try logFile()
    defer { cleanUp() }
    let handler = AgentToolHandler(
      makeToolbox: { throw AgentToolError.tartNotFound }, auditLogFile: log, clientName: "claude-code")

    _ = try await handler.call("list_vms", arguments: nil)

    #expect(AgentAuditLog(file: log).recent(limit: 10).first?.client == "claude-code")
  }

  @Test func recordsNothingWithoutAnAuditFile() async throws {
    let handler = AgentToolHandler { throw AgentToolError.tartNotFound }

    let result = try await handler.call("list_vms", arguments: nil)

    #expect(result.isError == true)
  }
}
