#!/bin/bash
# Runs one AMIA job on this Mac, started by launchd (see scripts/install-local.sh).
#   amia-run.sh daily     every 30 minutes; decides once per finished session, otherwise exits in a second
#   amia-run.sh intraday  every 15 minutes; does work only on weekdays 7:00-17:45 New York time
#   amia-run.sh monthly   on the 2nd of each month
# Jobs share one lock so they never touch the database at the same time. After a run that changed something,
# it asks GitHub to rebuild the dashboard (a manual workflow run, which GitHub starts at once, unlike its schedules).
set -uo pipefail

JOB="${1:?usage: amia-run.sh daily|intraday|monthly}"
RUNNER="${AMIA_RUNNER_DIR:-$HOME/amia-runner}"
LOGS="$HOME/Library/Logs/amia"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
mkdir -p "$LOGS"
exec >>"$LOGS/$JOB.log" 2>&1

stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

if [ "$JOB" = intraday ]; then
  dow=$(TZ=America/New_York date +%u)
  hm=$(TZ=America/New_York date +%H%M)
  if [ "$dow" -ge 6 ] || [ "$hm" -lt 0700 ] || [ "$hm" -ge 1745 ]; then exit 0; fi
fi

cd "$RUNNER" || { echo "$(stamp) no runner checkout at $RUNNER"; exit 1; }

# Wait up to an hour for another job to finish.
if [ -z "${AMIA_LOCKED:-}" ]; then
  exec env AMIA_LOCKED=1 /usr/bin/lockf -t 3600 "$LOGS/.lock" "$0" "$@"
fi

echo "=== $(stamp) $JOB"

# Take merged code from GitHub's main branch, but only fast-forward: never discard local commits.
if [ "$JOB" != intraday ] && git fetch -q origin main 2>/dev/null; then
  if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ] && git merge-base --is-ancestor HEAD origin/main; then
    before=$(git rev-parse HEAD:pyproject.toml)
    git checkout -q --detach origin/main && echo "updated to $(git log --oneline -1)"
    [ "$(git rev-parse HEAD:pyproject.toml)" != "$before" ] && .venv/bin/pip install -q ".[postgres]"
  fi
fi

set -a; . ./.env; set +a
export GITHUB_TOKEN="$(gh auth token 2>/dev/null)" GITHUB_REPOSITORY="rhnld25/amia"

out=$(.venv/bin/python -m amia "$JOB" 2>"$LOGS/$JOB.err.tmp"); rc=$?
grep -v " INFO " "$LOGS/$JOB.err.tmp" | tail -40; rm -f "$LOGS/$JOB.err.tmp"
echo "$out" | head -60
echo "exit $rc"

case "$out" in *already_decided*|*market_closed*) exit 0 ;; esac
if [ "$JOB" != monthly ]; then
  gh workflow run site.yml -R "$GITHUB_REPOSITORY" >/dev/null 2>&1 || echo "could not trigger the dashboard build"
fi
exit $rc
