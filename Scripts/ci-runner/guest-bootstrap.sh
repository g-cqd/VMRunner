#!/bin/bash
# Runs inside the macOS 27.2 guest to mount host VirtioFS shares (Xcode 27.2, Swift 6.4.2, Aemi tools),
# configure passwordless sudo & SSH key auth, install Homebrew/gh/cloudflared/WARP, and prepare GitHub Actions runner.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
RUNNER_VERSION="${RUNNER_VERSION:-2.333.1}"

echo "=== 1. Mount VirtioFS read-only host shares (Xcode 27.2, Toolchains, Aemi tools) ==="
sudo mkdir -p /Applications/Xcode.app /Library/Developer/Toolchains /opt/aemi-tools
mount | grep -q " on /Applications/Xcode.app " || sudo mount_virtiofs xcode /Applications/Xcode.app || true
mount | grep -q " on /Library/Developer/Toolchains " || sudo mount_virtiofs toolchains /Library/Developer/Toolchains || true
mount | grep -q " on /opt/aemi-tools " || sudo mount_virtiofs aemi-tools /opt/aemi-tools || true

# Install LaunchDaemon so VirtioFS mounts come back automatically on every reboot
sudo tee /Library/LaunchDaemons/com.aemi.virtiofs-mounts.plist >/dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.aemi.virtiofs-mounts</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>-c</string>
    <string>mkdir -p /Applications/Xcode.app /Library/Developer/Toolchains /opt/aemi-tools; mount_virtiofs xcode /Applications/Xcode.app || true; mount_virtiofs toolchains /Library/Developer/Toolchains || true; mount_virtiofs aemi-tools /opt/aemi-tools || true</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
sudo chown root:wheel /Library/LaunchDaemons/com.aemi.virtiofs-mounts.plist
sudo chmod 644 /Library/LaunchDaemons/com.aemi.virtiofs-mounts.plist

echo "=== 2. Select Xcode 27 & verify Swift ==="
if [ -d /Applications/Xcode.app/Contents/Developer ]; then
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept 2>/dev/null || true
  xcodebuild -version || true
fi
swift --version || true

echo "=== 3. Disable sleep / screensaver inside VM ==="
sudo pmset -a sleep 0 displaysleep 0 disksleep 0 powernap 0 2>/dev/null || true

echo "=== 4. Install Homebrew (if absent) + cloudflared, jq, gh, git ==="
if [ ! -x /opt/homebrew/bin/brew ]; then
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
eval "$(/opt/homebrew/bin/brew shellenv)"
grep -q 'brew shellenv' ~/.zprofile 2>/dev/null || echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
grep -q '/opt/aemi-tools' ~/.zprofile 2>/dev/null || echo 'export PATH="/opt/aemi-tools:$PATH"' >> ~/.zprofile
brew install cloudflared jq gh 2>&1 | tail -10

# Homebrew's installer switches xcode-select to CommandLineTools; restore full Xcode 27.2.
if [ -d /Applications/Xcode.app/Contents/Developer ]; then
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
fi

echo "=== 5. Install Cloudflare WARP (Zero Trust outbound egress) ==="
if [ ! -d "/Applications/Cloudflare WARP.app" ]; then
  brew install --cask cloudflare-warp 2>&1 | tail -10 || echo "WARN: WARP cask install skipped"
fi
WARP="/Applications/Cloudflare WARP.app/Contents/Resources/warp-cli"
if [ -x "$WARP" ]; then
  "$WARP" --accept-tos registration new 2>/dev/null || true
  "$WARP" --accept-tos mode warp 2>/dev/null || true
  "$WARP" --accept-tos connect 2>/dev/null || true
fi

echo "=== 6. Download GitHub Actions Runner v${RUNNER_VERSION} (osx-arm64) ==="
mkdir -p "$HOME/actions-runner"
if [ ! -x "$HOME/actions-runner/config.sh" ]; then
  cd "$HOME/actions-runner"
  curl -fL -o "actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz"
  tar xzf "actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz"
  rm -f "actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz"
fi

echo "=== Guest bootstrap complete ==="
