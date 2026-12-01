#!/bin/bash
# Registers a GitHub Actions self-hosted runner inside the guest VM for any g-cqd/<repo>
# (or org if given without slash), fetching a short-lived registration token via host `gh`.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
ROOT="${CI_VM_ROOT:-/Volumes/ExT2/ci-vm}"
TARGET="${1:-g-cqd/Sunset}"
HOST_LABEL="${RUNNER_HOST_LABEL:-$(hostname -s)}"
LABELS="${2:-self-hosted,macOS,ARM64,xcode-27,${HOST_LABEL}-vm}"
NAME_SUFFIX="${TARGET//\//-}"
RUNNER_NAME="${HOST_LABEL}-vm-${NAME_SUFFIX}"

if [[ "$TARGET" == */* ]]; then
  URL="https://github.com/$TARGET"
  TOKEN=$(gh api --method POST "repos/$TARGET/actions/runners/registration-token" --jq '.token')
else
  URL="https://github.com/$TARGET"
  TOKEN=$(gh api --method POST "orgs/$TARGET/actions/runners/registration-token" --jq '.token')
fi

VM_DIR="$ROOT/instances/macos-27.2-runner"
"$ROOT/scripts/vm-ctl.sh" ssh "$VM_DIR" "bash -s" <<REMOTE
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/opt/aemi-tools:\$PATH"
INST="\$HOME/runners/${NAME_SUFFIX}"
mkdir -p "\$INST"
if [ ! -x "\$INST/config.sh" ]; then
  cp -cR "\$HOME/actions-runner/." "\$INST/"
fi
cd "\$INST"
./svc.sh stop 2>/dev/null || true
./svc.sh uninstall 2>/dev/null || true
./config.sh --unattended --replace --url "$URL" --token "$TOKEN" --name "$RUNNER_NAME" --labels "$LABELS" --work "_work"
./svc.sh install
./svc.sh start
./svc.sh status
REMOTE
echo "Registered and started runner '$RUNNER_NAME' for $TARGET (labels: $LABELS)"
