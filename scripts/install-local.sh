#!/bin/bash
# Installs AMIA's scheduled jobs on this Mac (launchd), replacing GitHub's schedules.
#   - clones the repo to ~/amia-runner (outside Desktop, which macOS shields from background jobs)
#   - gives it its own virtualenv and a copy of .env
#   - loads four launch agents: daily, intraday, monthly, and one that keeps the Mac from idle-sleeping
# Re-run it after changing this script. scripts/uninstall-local.sh removes the agents.
set -euo pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
RUNNER="$HOME/amia-runner"
AGENTS="$HOME/Library/LaunchAgents"
PY="${AMIA_PYTHON:-/opt/homebrew/bin/python3}"
mkdir -p "$AGENTS" "$HOME/Library/Logs/amia"

if [ ! -d "$RUNNER/.git" ]; then
  git clone -q "$SRC" "$RUNNER"
  git -C "$RUNNER" remote set-url origin "$(git -C "$SRC" remote get-url origin)"
fi
git -C "$RUNNER" fetch -q "$SRC" HEAD && git -C "$RUNNER" checkout -q --detach FETCH_HEAD
[ -x "$RUNNER/.venv/bin/python" ] || "$PY" -m venv "$RUNNER/.venv"
"$RUNNER/.venv/bin/pip" install -q --upgrade pip
(cd "$RUNNER" && .venv/bin/pip install -q ".[postgres]")
install -m 600 "$SRC/.env" "$RUNNER/.env"

agent() {  # label, then the plist body that goes inside <dict>
  local plist="$AGENTS/$1.plist"
  launchctl bootout "gui/$(id -u)/$1" 2>/dev/null || true
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$1</string>
$2
</dict>
</plist>
EOF
  launchctl bootstrap "gui/$(id -u)" "$plist"
}

run() { echo "  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$RUNNER/scripts/amia-run.sh</string><string>$1</string></array>"; }

agent com.amia.daily "$(run daily)
  <key>StartInterval</key><integer>1800</integer>
  <key>RunAtLoad</key><true/>"
agent com.amia.intraday "$(run intraday)
  <key>StartInterval</key><integer>900</integer>"
agent com.amia.monthly "$(run monthly)
  <key>StartCalendarInterval</key><dict><key>Day</key><integer>2</integer><key>Hour</key><integer>8</integer><key>Minute</key><integer>10</integer></dict>"
agent com.amia.awake "  <key>ProgramArguments</key><array><string>/usr/bin/caffeinate</string><string>-i</string></array>
  <key>KeepAlive</key><true/>
  <key>RunAtLoad</key><true/>"

echo "Installed. Runner: $RUNNER  Logs: ~/Library/Logs/amia/"
launchctl list | grep com.amia || true
