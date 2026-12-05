#!/usr/bin/env bash
# Verify a deployment answers correctly. Run from anywhere:
#   ./smoke_test.sh <ec2-host> [device-id]
set -e
H="${1:?usage: ./smoke_test.sh <ec2-host> [device-id]}"
D="${2:-rpi-1}"
echo "health:"; curl -fsS "http://$H/health"; echo
echo "activity:"; curl -fsS "http://$H/activity?device_id=$D"; echo
echo "history:"; curl -fsS "http://$H/history?device_id=$D&limit=3"; echo
