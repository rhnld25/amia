#!/bin/bash
# Removes AMIA's launch agents. Leaves ~/amia-runner and the logs in place.
for label in com.amia.daily com.amia.intraday com.amia.monthly com.amia.awake; do
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
  rm -f "$HOME/Library/LaunchAgents/$label.plist"
done
echo "AMIA launch agents removed."
