#!/usr/bin/env bash
# Serve build/site on localhost, and run the Cloudflare tunnel if it is set up.
# The hostname and origin are configured on the Cloudflare side; this machine
# only needs the tunnel token, which must stay out of the repository.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
token="$HOME/.config/rv64/tunnel.token"

python3 "$root/tools/status/build_site.py"
python3 -m http.server 8064 --bind 127.0.0.1 --directory "$root/build/site" &
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT

if [ -f "$token" ]; then
  "$HOME/.local/bin/cloudflared" tunnel --no-autoupdate run --token-file "$token" &
else
  echo "no tunnel token at $token; serving locally only"
fi
wait -n
