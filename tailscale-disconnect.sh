#!/bin/bash
# Disconnect from Tailscale

echo "Disconnecting from Tailscale..."
sudo tailscale down
echo "✅ Disconnected"
