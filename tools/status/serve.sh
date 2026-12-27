#!/usr/bin/env bash
# Serve build/site on localhost, and run the Cloudflare tunnel if it is set up.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
config="$HOME/.cloudflared/rv64-status.yml"

python3 "$root/tools/status/build_site.py"
python3 -m http.server 8064 --bind 127.0.0.1 --directory "$root/build/site" &
trap 'kill $(jobs -p) 2>/dev/null' EXIT

if [ -f "$config" ]; then
  "$HOME/.local/bin/cloudflared" tunnel --config "$config" run &
else
  echo "no tunnel config at $config; serving locally only"
fi
wait -n
