#!/bin/bash
# Headless macOS CI VM controller built on VMRunner's VMHelper.
# Uses CI_VM_ROOT (default /Volumes/ExT2/ci-vm) as storage root.
set -euo pipefail

ROOT="${CI_VM_ROOT:-/Volumes/ExT2/ci-vm}"
BIN="${CI_VM_BIN:-$ROOT/bin/VMHelper}"
BASE_BUNDLE="$ROOT/images/macos-27.2-base"
RUNNER_BUNDLE="$ROOT/instances/macos-27.2-runner"
LOG_DIR="$ROOT/logs"
mkdir -p "$ROOT/images" "$ROOT/instances" "$LOG_DIR"

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [args]
  install   <ipsw-path> [cpus=6] [mem-mib=10240] [disk-gib=64]   Restore macOS IPSW into base bundle
  clone     [src=$BASE_BUNDLE] [dst=$RUNNER_BUNDLE]              APFS CoW clone bundle
  write-descriptor <bundle-dir> [--provision-pw <pw-file>]       Write VMHelper JSON descriptor with VirtioFS shares
  start     [bundle=$RUNNER_BUNDLE] [--restore]                  Start VM headless in background (logs -> $LOG_DIR)
  save      [bundle=$RUNNER_BUNDLE]                              Send SIGUSR1 -> pause + compressed snapshot save
  stop      [bundle=$RUNNER_BUNDLE]                              Send SIGTERM -> graceful guest shutdown
  ip        [bundle=$RUNNER_BUNDLE]                              Look up guest DHCP IP from MAC in /var/db/dhcpd_leases
  ssh       [bundle=$RUNNER_BUNDLE] [ssh-args...]                SSH into the guest as runner user
  status    [bundle=$RUNNER_BUNDLE]                              Show PID, MAC, IP, and snapshot state
EOF
}

bundle_mac() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("macPlatform",{}).get("macAddress",""))' "$1/descriptor.json"
}

bundle_ip() {
  local mac
  mac=$(bundle_mac "$1" | tr '[:upper:]' '[:lower:]')
  [ -n "$mac" ] || return 1
  # Normalize MAC leading zeros as Apple bootpd strips leading 0 in octets (e.g. 02 -> 2)
  python3 - "$mac" <<'PY'
import re, sys
target = ":".join(f"{int(x,16):x}" for x in sys.argv[1].split(":"))
try:
    text = open("/var/db/dhcpd_leases").read()
except OSError:
    sys.exit(1)
ips = []
for block in re.findall(r'\{([^}]*)\}', text, re.S):
    hw = re.search(r'hw_address=1,([0-9a-fA-F:]+)', block)
    ip = re.search(r'ip_address=([0-9.]+)', block)
    if hw and ip:
        norm = ":".join(f"{int(x,16):x}" for x in hw.group(1).split(":"))
        if norm == target:
            ips.append(ip.group(1))
if ips:
    print(ips[-1])
else:
    sys.exit(1)
PY
}

write_descriptor() {
  local bundle="$1"
  shift
  local pw_file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --provision-pw) pw_file="$2"; shift 2 ;;
      *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
  done
  python3 - "$bundle" "$pw_file" <<'PY'
import json, os, sys
bundle, pw_file = sys.argv[1], sys.argv[2]
desc_path = os.path.join(bundle, "descriptor.json")
desc = json.load(open(desc_path))
mac = desc.setdefault("macPlatform", {})
shares = []
if os.path.isdir("/Applications/Xcode.app"):
    shares.append({"tag": "xcode", "path": "/Applications/Xcode.app", "readOnly": True})
toolchains_dir = os.path.expanduser("~/Library/Developer/Toolchains")
if os.path.isdir(toolchains_dir):
    shares.append({"tag": "toolchains", "path": toolchains_dir, "readOnly": True})
aemi_bin = os.path.join(os.path.dirname(os.path.dirname(bundle)), "aemi-tools")
os.makedirs(aemi_bin, exist_ok=True)
shares.append({"tag": "aemi-tools", "path": aemi_bin, "readOnly": True})
mac["shares"] = shares
mac["allowMemoryOvercommitment"] = False
mac["savedState"] = os.path.join(bundle, "vm-state.vzvmsave")
if pw_file:
    mac["provisioning"] = {
        "fullName": "CI Runner",
        "username": "runner",
        "passwordFile": pw_file,
        "logsInAutomatically": True,
        "enablesRemoteLogin": True,
    }
else:
    mac.pop("provisioning", None)
json.dump(desc, open(desc_path, "w"), indent=2, sort_keys=True)
print(f"Updated {desc_path} (shares={len(shares)}, provisioning={'yes' if pw_file else 'no'})")
PY
}

cmd="${1:-}"
[ -n "$cmd" ] || { usage; exit 2; }
shift

case "$cmd" in
  install)
    ipsw="$1"
    cpus="${2:-6}"
    mem="${3:-10240}"
    disk="${4:-64}"
    "$BIN" --install-macos --ipsw "$ipsw" --bundle "$BASE_BUNDLE" --cpus "$cpus" --memory-mib "$mem" --disk-gib "$disk"
    ;;
  clone)
    src="${1:-$BASE_BUNDLE}"
    dst="${2:-$RUNNER_BUNDLE}"
    "$BIN" --clone --from "$src" --to "$dst"
    ;;
  write-descriptor)
    write_descriptor "$@"
    ;;
  start)
    bundle="$RUNNER_BUNDLE"
    extra=()
    for arg in "$@"; do
      if [ "$arg" = "--restore" ]; then extra+=("--restore"); else bundle="$arg"; fi
    done
    name=$(basename "$bundle")
    pidfile="$bundle/vm.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
      echo "VM $name already running (PID $(cat "$pidfile"))"
      exit 0
    fi
    nohup "$BIN" --start --descriptor "$bundle/descriptor.json" --no-time-limit ${extra[@]+"${extra[@]}"} \
      >"$LOG_DIR/$name.log" 2>&1 </dev/null &
    echo $! > "$pidfile"
    echo "Started VM $name PID=$(cat "$pidfile") log=$LOG_DIR/$name.log"
    ;;
  save)
    bundle="${1:-$RUNNER_BUNDLE}"
    pid=$(cat "$bundle/vm.pid")
    kill -USR1 "$pid"
    echo "Sent SIGUSR1 (compressed snapshot save) to PID $pid"
    ;;
  stop)
    bundle="${1:-$RUNNER_BUNDLE}"
    pid=$(cat "$bundle/vm.pid")
    kill -TERM "$pid"
    echo "Sent SIGTERM to PID $pid"
    ;;
  ip)
    bundle="${1:-$RUNNER_BUNDLE}"
    bundle_ip "$bundle"
    ;;
  ssh)
    bundle="$RUNNER_BUNDLE"
    if [ $# -gt 0 ] && [ -d "$1" ]; then bundle="$1"; shift; fi
    ip=$(bundle_ip "$bundle")
    exec ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$ROOT/keys/runner_ed25519" "runner@$ip" "$@"
    ;;
  status)
    bundle="${1:-$RUNNER_BUNDLE}"
    pid="(stopped)"
    if [ -f "$bundle/vm.pid" ] && kill -0 "$(cat "$bundle/vm.pid")" 2>/dev/null; then
      pid="PID $(cat "$bundle/vm.pid")"
    fi
    mac=$(bundle_mac "$bundle" 2>/dev/null || echo "?")
    ip=$(bundle_ip "$bundle" 2>/dev/null || echo "(no lease yet)")
    snap="no"
    [ -f "$bundle/vm-state.vzvmsave" ] && snap=$(ls -lh "$bundle/vm-state.vzvmsave" | awk '{print $5}')
    echo "bundle=$bundle status=$pid mac=$mac ip=$ip snapshot=$snap"
    ;;
  *)
    usage; exit 2 ;;
esac
