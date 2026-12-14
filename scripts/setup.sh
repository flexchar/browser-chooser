#!/bin/zsh
# Build, install, and open Browser Chooser. Does not change the default browser.
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root_dir"
./scripts/build-app.sh
./scripts/install-app.sh
open "/Applications/Browser Chooser.app"
print ""
print "Browser Chooser is open."
print "Click \"Use this for web links\". macOS may ask you to confirm."
print "Then click any link and press a number."
