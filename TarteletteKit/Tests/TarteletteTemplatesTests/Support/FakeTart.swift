import Foundation
import TarteletteCLI
import TarteletteCore

/// A throwaway `tart` stand-in for the template provisioner: a bash script that logs one summary
/// line per invocation and acts on a temporary `TART_HOME`.
///
/// `clone` creates the VM directory and prints progress (or hangs with `clone-hangs`); `run` marks
/// the VM running and stays alive; `exec … true` requires a running VM and `agent-answers`; any other
/// `exec` is the recipe (logged as `exec <vm> recipe <docker|k3s> key=<key>`, prints `recipe-stdout`
/// / `recipe-stderr`, exits with `recipe-exit`, or hangs with `recipe-hangs`, ignoring SIGINT when
/// `recipe-ignores-int` exists) or the kubeconfig read (prints `kubeconfig`).
struct FakeTart {
  let directory: URL
  let environment: TartEnvironment

  init(in root: URL) throws {
    directory = root.appendingPathComponent("fake-tart", isDirectory: true)
    let home = root.appendingPathComponent("tart-home", isDirectory: true)
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: home.appendingPathComponent("vms"), withIntermediateDirectories: true)
    let executable = directory.appendingPathComponent("tart")
    try Self.script.write(to: executable, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    environment = TartEnvironment(
      executable: executable, paths: TartPaths(home: home), extraVariables: ["FAKE_TART_DIR": directory.path])
  }

  var client: TartClient { TartClient(environment: environment) }

  var calls: [String] {
    let text = (try? String(contentsOf: directory.appendingPathComponent("calls.log"), encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }

  /// Creates a stopped (or `state`) Linux VM.
  func addVM(_ name: String, state: String = "stopped") throws {
    let vm = environment.paths.vmDirectory(name)
    try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: true)
    try #"{"version":1,"os":"linux","arch":"arm64"}"#.write(
      to: environment.paths.configFile(name), atomically: true, encoding: .utf8)
    try state.write(to: directory.appendingPathComponent("state-\(name)"), atomically: true, encoding: .utf8)
  }

  /// Creates (or, with nil, removes) a file the script checks.
  func setFlag(_ name: String, _ contents: String? = "") throws {
    let file = directory.appendingPathComponent(name)
    if let contents {
      try contents.write(to: file, atomically: true, encoding: .utf8)
    } else {
      try? FileManager.default.removeItem(at: file)
    }
  }

  /// Kills processes left by a hanging clone or recipe.
  func killLeftovers() {
    let text = (try? String(contentsOf: directory.appendingPathComponent("pids"), encoding: .utf8)) ?? ""
    for line in text.split(separator: "\n") {
      if let pid = Int32(line) { kill(pid, SIGKILL) }
    }
  }

  /// Whether a process the script recorded is still alive.
  func isAlive(_ marker: String) -> Bool {
    guard let text = try? String(contentsOf: directory.appendingPathComponent("pid-\(marker)"), encoding: .utf8),
      let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return false }
    return kill(pid, 0) == 0
  }

  /// Wait for the child to install its signal handlers before testing cancellation.
  func waitForRecipe() async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    while !isAlive("recipe") {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(50))
    }
    return true
  }

  static let script = #"""
    #!/bin/bash
    D="$FAKE_TART_DIR"
    log() { printf '%s\n' "$*" >> "$D/calls.log"; }
    case "$1" in
      list)
        log list
        printf '['; sep=""
        for dir in "$TART_HOME"/vms/*/; do
          [ -d "$dir" ] || continue
          name=$(basename "$dir")
          state=$(cat "$D/state-$name" 2>/dev/null || echo stopped)
          printf '%s{"Name":"%s","Source":"local","State":"%s","Disk":20,"Size":5}' "$sep" "$name" "$state"; sep=,
        done
        printf ']\n'
        ;;
      clone)
        log "clone $2 $3"
        if [ -f "$D/clone-fails" ]; then echo "Error: no space left on device" >&2; exit 1; fi
        if [ -f "$D/clone-hangs" ]; then echo "0%"; echo $$ >> "$D/pids"; exec sleep 20; fi
        echo "pulling manifest..."; echo "0%"; echo "40%"; echo "100%"
        mkdir -p "$TART_HOME/vms/$3"
        printf '{"version":1,"os":"linux","arch":"arm64"}' > "$TART_HOME/vms/$3/config.json"
        ;;
      run)
        log "$*"
        echo "booting $2"
        if [ -f "$D/run-fails" ]; then echo "Error: the virtual machine failed to start" >&2; exit 1; fi
        echo running > "$D/state-$2"
        while [ -d "$D" ] && kill -0 "$PPID" 2>/dev/null; do sleep 0.5; done
        ;;
      exec)
        vm=$2; shift 2
        if [ "$*" = true ]; then
          if [[ -f "$D/agent-answers" && -f "$D/state-$vm" && $(<"$D/state-$vm") == running ]]; then
            log "exec $vm ready"
            exit 0
          fi
          log "exec $vm not-ready"
          echo "Error: failed to connect to the guest agent" >&2; exit 1
        fi
        if [[ "$*" == *"/etc/rancher/k3s/k3s.yaml"* ]]; then
          log "exec $vm kubeconfig"
          [ -f "$D/kubeconfig" ] && { cat "$D/kubeconfig"; exit 0; }
          echo "cat: /etc/rancher/k3s/k3s.yaml: No such file or directory" >&2; exit 1
        fi
        template=unknown
        [[ "$*" == *docker-ce* ]] && template=docker
        [[ "$*" == *get.k3s.io* ]] && template=k3s
        log "exec $vm recipe $template key=${*: -2:1}"
        if [ -f "$D/recipe-hangs" ]; then
          [ -f "$D/recipe-ignores-int" ] && trap '' INT
          echo $$ >> "$D/pids"
          echo $$ > "$D/pid-recipe"
          exec sleep 20
        fi
        [ -f "$D/recipe-stdout" ] && cat "$D/recipe-stdout"
        [ -f "$D/recipe-stderr" ] && cat "$D/recipe-stderr" >&2
        exit "$(cat "$D/recipe-exit" 2>/dev/null || echo 0)"
        ;;
      *) log "$1"; echo "unexpected $1" >&2; exit 1 ;;
    esac
    """#
}
