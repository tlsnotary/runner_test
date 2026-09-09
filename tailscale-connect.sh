#!/bin/bash
# Tailscale connection script with split routing + DNS passthrough
# Usage: ./tailscale-connect.sh

AUTH_KEY="tskey-auth-koXtKx1E8z11CNTRL-FBa89eq5ft2ChimZuiXDt2nFjPnAtD7nG"

echo "Connecting to Tailscale with split routing and local DNS..."
sudo tailscale up \
  --authkey="$AUTH_KEY" \
  --accept-routes=false \
  --accept-dns=false

echo ""
echo "✅ Connected. Tailscale status:"
tailscale status
