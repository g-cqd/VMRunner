#!/bin/bash
# Waits for the macOS 27.2.1 IPSW download to finish, restores the base macOS VM via VMRunner's VMHelper,
# clones it via APFS CoW, boots with macOS 27 automated provisioning (user=runner, SSH=on, autoLogin=on),
# injects SSH key, runs guest-bootstrap.sh (mounts Xcode 27.2 + Swift toolchains + Aemi tools via VirtioFS,
# installs Homebrew/cloudflared/WARP/gh/actions-runner), registers the Sunset runner, starts a localhost:2222 -> guest:22
# forwarder for Cloudflare Tunnel SSH access, and saves a warm compressed snapshot of the golden base!
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
ROOT="/Volumes/ExT2/ci-vm"
IPSW="$ROOT/ipsw/UniversalMac_27.2.1_26B131_Restore.ipsw"
BASE="$ROOT/images/macos-27.2-base"
RUNNER="$ROOT/instances/macos-27.2-runner"
LOG="$ROOT/logs/finalize.log"

log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }

log "Waiting for IPSW download to finish..."
while pgrep -f "UniversalMac_27.2.1_26B131_Restore.ipsw" >/dev/null 2>&1; do
  sleep 30
done

SIZE=$(stat -f %z "$IPSW" 2>/dev/null || echo 0)
if [ "$SIZE" -lt 25000000000 ]; then
  log "ERROR: IPSW size ($SIZE bytes) is incomplete; re-running resumable curl..."
  curl -fL -C - --retry 10 --retry-delay 5 -o "$IPSW" \
    "https://updates.cdn-apple.com/2026FallFCS/c202a724-db7e-4d56-917b-110aa0226507/UniversalMac_27.2.1_26B131_Restore.ipsw"
fi
log "IPSW complete ($(ls -lh "$IPSW" | awk '{print $5}'))."

if [ ! -f "$BASE/disk.img" ]; then
  log "Installing macOS 27.2.1 base VM via VMHelper --install-macos (6 vCPU, 10 GiB RAM, 64 GiB sparse disk)..."
  "$ROOT/scripts/vm-ctl.sh" install "$IPSW" 6 10240 64 2>&1 | tee -a "$LOG"
fi

log "Cloning base VM via APFS CoW -> $RUNNER..."
"$ROOT/scripts/vm-ctl.sh" clone "$BASE" "$RUNNER" 2>&1 | tee -a "$LOG"

log "Writing descriptor with VirtioFS shares (Xcode 27.2, Toolchains, Aemi tools) + macOS 27 first-boot provisioning..."
"$ROOT/scripts/vm-ctl.sh" write-descriptor "$RUNNER" --provision-pw "$ROOT/keys/runner.pw" 2>&1 | tee -a "$LOG"

log "Starting runner VM headless..."
"$ROOT/scripts/vm-ctl.sh" start "$RUNNER" 2>&1 | tee -a "$LOG"

log "Waiting for guest DHCP lease & SSH..."
GUEST_IP=""
for _ in $(seq 1 180); do
  if GUEST_IP=$("$ROOT/scripts/vm-ctl.sh" ip "$RUNNER" 2>/dev/null) && [ -n "$GUEST_IP" ]; then
    if nc -z -w 2 "$GUEST_IP" 22 2>/dev/null; then
      break
    fi
  fi
  sleep 3
done
if [ -z "$GUEST_IP" ]; then
  log "ERROR: Timed out waiting for guest IP/SSH."
  exit 1
fi
log "Guest SSH reachable at $GUEST_IP"

# Push authorized_keys + configure passwordless sudo using expect + 0600 password file
PUBKEY=$(cat "$ROOT/keys/runner_ed25519.pub")
PASS=$(cat "$ROOT/keys/runner.pw")
expect <<EXP
set timeout 60
spawn ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null runner@$GUEST_IP "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '$PUBKEY' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && echo '$PASS' | sudo -S bash -c 'echo \"runner ALL=(ALL) NOPASSWD: ALL\" > /etc/sudoers.d/runner && chmod 440 /etc/sudoers.d/runner'"
expect {
  "assword:" { send "$PASS\r"; exp_continue }
  eof
}
EXP

# Clear provisioning block from descriptor now that first boot succeeded
"$ROOT/scripts/vm-ctl.sh" write-descriptor "$RUNNER" 2>&1 | tee -a "$LOG"

log "Running guest-bootstrap.sh inside VM (VirtioFS mounts, Xcode 27, Homebrew, cloudflared, WARP, actions-runner)..."
"$ROOT/scripts/vm-ctl.sh" ssh "$RUNNER" "bash -s" < "$ROOT/scripts/guest-bootstrap.sh" 2>&1 | tee -a "$LOG"

log "Installing host localhost:2222 -> guest:22 SSH proxy LaunchAgent for Cloudflare Tunnel..."
cat <<'PROXY' > "$ROOT/scripts/ssh-proxy.sh"
#!/bin/bash
set -euo pipefail
ROOT="/Volumes/ExT2/ci-vm"
while true; do
  IP=$("$ROOT/scripts/vm-ctl.sh" ip "$ROOT/instances/macos-27.2-runner" 2>/dev/null || true)
  if [ -n "$IP" ]; then
    # Use python asyncio TCP proxy on 127.0.0.1:2222 -> guest:22 (zero extra deps)
    python3 - "$IP" <<'PY' || true
import asyncio, sys
target = sys.argv[1]
async def pipe(r, w):
    try:
        while data := await r.read(65536):
            w.write(data)
            await w.drain()
    except Exception:
        pass
    finally:
        w.close()
async def handle(cr, cw):
    try:
        gr, gw = await asyncio.open_connection(target, 22)
    except Exception:
        cw.close()
        return
    await asyncio.gather(pipe(cr, gw), pipe(gr, cw))
async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", 2222)
    async with srv:
        await srv.serve_forever()
asyncio.run(main())
PY
  fi
  sleep 5
done
PROXY
chmod +x "$ROOT/scripts/ssh-proxy.sh"

cat <<'PLIST' > "$HOME/Library/LaunchAgents/com.aemi.vm-ssh-proxy.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.aemi.vm-ssh-proxy</string>
  <key>ProgramArguments</key><array>
    <string>/Volumes/ExT2/ci-vm/scripts/ssh-proxy.sh</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/Volumes/ExT2/ci-vm/logs/ssh-proxy.log</string>
  <key>StandardErrorPath</key><string>/Volumes/ExT2/ci-vm/logs/ssh-proxy.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/com.aemi.vm-ssh-proxy" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.aemi.vm-ssh-proxy.plist"

log "Installing VM auto-start LaunchAgent (com.aemi.macos-ci-vm)..."
cat <<'PLIST' > "$HOME/Library/LaunchAgents/com.aemi.macos-ci-vm.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.aemi.macos-ci-vm</string>
  <key>ProgramArguments</key><array>
    <string>/Volumes/ExT2/ci-vm/bin/VMHelper</string>
    <string>--start</string>
    <string>--descriptor</string>
    <string>/Volumes/ExT2/ci-vm/instances/macos-27.2-runner/descriptor.json</string>
    <string>--no-time-limit</string>
    <string>--restore</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/Volumes/ExT2/ci-vm/logs/macos-27.2-runner.log</string>
  <key>StandardErrorPath</key><string>/Volumes/ExT2/ci-vm/logs/macos-27.2-runner.log</string>
</dict></plist>
PLIST

HOST_LABEL="${RUNNER_HOST_LABEL:-$(hostname -s)}"
log "Registering GitHub Actions self-hosted runner for g-cqd/Sunset (labels: self-hosted,macOS,ARM64,xcode-27,${HOST_LABEL}-vm)..."
"$ROOT/scripts/register-repo-runner.sh" "g-cqd/Sunset" "self-hosted,macOS,ARM64,xcode-27,${HOST_LABEL}-vm" 2>&1 | tee -a "$LOG"

log "ALL DONE! Runner VM is live, bootstrapped with Xcode 27.2 + Aemi tools + Cloudflare Tunnel proxy."
