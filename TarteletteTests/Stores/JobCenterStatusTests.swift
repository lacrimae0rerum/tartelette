import Foundation
import Testing
import TarteletteKit
@testable import Tartelette

/// FIX-06 · a status line from Tart shows up as one row in the job's output (it used to add two),
/// while two genuinely identical status lines still show as two rows.
@MainActor
@Suite("Activity: status lines and output rows")
struct JobCenterStatusTests {
  @MainActor
  private struct Harness {
    let directory: URL
    let suite: String
    let jobs: JobCenter

    static func make(script: String) throws -> Harness {
      let fm = FileManager.default
      let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      let suite = "jobs." + UUID().uuidString
      let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, secrets: MemorySecretStore())
      let executable = directory.appendingPathComponent("tart")
      try script.write(to: executable, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
      settings.tartExecutablePath = executable.path
      settings.tartHome = directory.appendingPathComponent("home").path
      let context = TartContext()
      context.reload(settings: settings)
      return Harness(directory: directory, suite: suite, jobs: JobCenter(context: context, settings: settings))
    }

    func dispose() {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
  }

  @Test func oneStatusLineIsOneRow() async throws {
    let harness = try Harness.make(script: "#!/bin/sh\nprintf '2.43.0\\n'\n")
    defer { harness.dispose() }

    try await harness.jobs.runAndWait(.version)

    let job = harness.jobs.jobs[0]
    #expect(job.lines.map(\.text) == ["2.43.0"])
    #expect(job.phase == "2.43.0")
  }

  @Test func twoIdenticalStatusLinesStayTwoRows() async throws {
    let harness = try Harness.make(script: "#!/bin/sh\nprintf 'copying\\ncopying\\n'\n")
    defer { harness.dispose() }

    try await harness.jobs.runAndWait(.version)

    let job = harness.jobs.jobs[0]
    #expect(job.lines.map(\.text) == ["copying", "copying"])
    #expect(job.phase == "copying")
  }
}
