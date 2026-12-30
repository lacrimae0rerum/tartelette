import Foundation
import TarteletteCore

/// The recipes that turn a fresh Ubuntu VM into a `LinuxTemplate`, as argv arrays for any
/// `GuestTransport` (in practice `tart exec`, which runs as the image's `admin` user).
///
/// The recipes are POSIX sh (Ubuntu's `/bin/sh` is dash) and idempotent: running one again after a
/// failure continues where it stopped. Progress lines start with `stepPrefix`; the last line of a
/// successful run is `readyMarker user=<guest user>`.
public enum TemplateScripts {
  public static let stepPrefix = "==> "
  public static let readyMarker = "TARTELETTE_TEMPLATE_READY"
  /// Where k3s writes its admin kubeconfig (root-only, mode 600).
  public static let kubeconfigPath = "/etc/rancher/k3s/k3s.yaml"
  /// How long a recipe waits for Docker to answer or for the k3s node to be Ready.
  public static let defaultReadinessTimeoutSeconds = 300

  /// Provisions `template` and authorizes `authorizedKey` (one OpenSSH public key line) for the
  /// guest user. The key is passed as an argument, never spliced into the script.
  public static func provision(
    _ template: LinuxTemplate, authorizedKey: String, readinessTimeoutSeconds: Int = defaultReadinessTimeoutSeconds
  ) -> [String] {
    let body =
      switch template {
      case .docker: docker
      case .k3s: k3s
      }
    return GuestScripts.userCommand(
      ["/bin/sh", "-c", prelude + authorizeKey + body + ready, "tartelette", authorizedKey, String(readinessTimeoutSeconds)],
      os: .linux)
  }

  /// The guest user named by the ready line of a recipe's output, or nil when the recipe didn't finish.
  public static func readyUser(in output: String) -> String? {
    let prefix = readyMarker + " user="
    guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix(prefix) }) else { return nil }
    let user = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    return user.isEmpty ? nil : user
  }

  /// Prints the k3s admin kubeconfig.
  public static func readKubeconfig() -> [String] {
    GuestScripts.userCommand(
      ["/bin/sh", "-c", #"S=; [ "$(id -u)" = 0 ] || S="sudo -n"; exec $S cat "$1""#, "tartelette", kubeconfigPath],
      os: .linux)
  }

  // MARK: Recipe parts

  /// `$1` is the public key, `$2` the readiness timeout in seconds. `$S` runs a command as root.
  static let prelude = #"""
    set -eu
    key=$1; limit=$2
    step() { printf '\#(stepPrefix)%s\n' "$1"; }
    fail() { printf '%s\n' "$1" >&2; exit 1; }
    S=; [ "$(id -u)" = 0 ] || S="sudo -n"
    [ -z "$S" ] || $S true 2>/dev/null || fail "The guest user needs passwordless sudo."
    u=$(id -un)
    # The guest agent's environment has only PATH and TERM.
    HOME=${HOME:-$(getent passwd "$u" 2>/dev/null | cut -d: -f6)}
    [ -n "$HOME" ] || fail "Couldn't find the home folder of $u."
    # waitfor <what> <command…>: retries the command once a second until it succeeds.
    waitfor() {
      what=$1; shift; i=0
      until "$@" >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt "$limit" ] || fail "$what didn't become ready within $limit seconds."
        sleep 1
      done
    }
    aptget() { $S env DEBIAN_FRONTEND=noninteractive apt-get -q -y -o DPkg::Lock::Timeout=300 "$@"; }

    """#

  static let authorizeKey = #"""
    step "Authorizing Tartelette's SSH key"
    nl=$(printf '\nx'); nl=${nl%x}
    case $key in
      *"$nl"*) fail "The key isn't a single SSH public key." ;;
      ssh-* | ecdsa-*) ;;
      *) fail "The key isn't a single SSH public key." ;;
    esac
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    keys=$HOME/.ssh/authorized_keys
    touch "$keys"
    chmod 600 "$keys"
    grep -qxF -- "$key" "$keys" || printf '%s\n' "$key" >> "$keys"

    """#

  /// Docker Engine from Docker's apt repository, as docs.docker.com/engine/install/ubuntu
  /// describes. Compose and Buildx are part of that install and of what the template promises
  /// (finding 19): they're checked before skipping the install and verified before the ready line.
  static let docker = #"""
    step "Installing Docker Engine"
    if command -v docker >/dev/null 2>&1 \
       && docker compose version >/dev/null 2>&1 \
       && docker buildx version >/dev/null 2>&1; then
      echo "Docker Engine, Compose and Buildx are already installed."
    else
      command -v apt-get >/dev/null 2>&1 || fail "This template needs Ubuntu: apt-get wasn't found."
      aptget update
      aptget install ca-certificates curl
      $S install -m 0755 -d /etc/apt/keyrings
      $S curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
      $S chmod a+r /etc/apt/keyrings/docker.asc
      suite=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
      printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
        "$suite" "$(dpkg --print-architecture)" | $S tee /etc/apt/sources.list.d/docker.sources >/dev/null
      aptget update
      aptget install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi
    step "Starting Docker"
    $S systemctl enable --now docker
    $S usermod -aG docker "$u"
    waitfor "Docker" $S docker info
    printf 'Docker %s\n' "$($S docker version --format '{{.Server.Version}}')"
    step "Verifying Docker Compose and Buildx"
    $S docker compose version || fail "Docker Compose isn't working; provision again once it is."
    $S docker buildx version || fail "Docker Buildx isn't working; provision again once it is."

    """#

  /// k3s from its official installer. The installer is downloaded to a file first: piped into sh,
  /// a failed download would run an empty script and look like success.
  static let k3s = #"""
    step "Installing k3s"
    if command -v k3s >/dev/null 2>&1; then
      echo "k3s is already installed."
    else
      installer=$(mktemp)
      trap 'rm -f "$installer"' EXIT
      curl -sfL -o "$installer" https://get.k3s.io || fail "Couldn't download the k3s installer from get.k3s.io."
      $S sh "$installer"
    fi
    step "Waiting for the k3s node"
    nodeready() { $S k3s kubectl get nodes --no-headers 2>/dev/null | grep -q ' Ready '; }
    waitfor "The k3s node" nodeready
    $S k3s --version | head -n 1

    """#

  // A hard stop immediately after provisioning can otherwise leave zero-byte k3s credentials.
  static let ready = #"""
    sync || fail "Could not flush the guest disk."
    printf '\#(readyMarker) user=%s\n' "$u"
    """#
}
