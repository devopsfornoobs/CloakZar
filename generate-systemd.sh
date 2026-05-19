#!/usr/bin/env bash
# ==============================================================================
# generate-systemd.sh — Generate a systemd service unit for an air-gap container
# Can write to /etc/systemd (root) or ~/.config/systemd/user (rootless)
# ==============================================================================
set -euo pipefail

CONTAINER_NAME="${1:-"airgap-app"}"
RUNTIME="${2:-"docker"}"
ROOTLESS="${3:-"auto"}"   # auto | yes | no

UNIT_NAME="airgap-${CONTAINER_NAME}"

if [[ "$ROOTLESS" == "auto" ]]; then
  [[ "$(id -u)" == "0" ]] && ROOTLESS="no" || ROOTLESS="yes"
fi

if [[ "$ROOTLESS" == "yes" ]]; then
  UNIT_DIR="${HOME}/.config/systemd/user"
  ENABLE_CMD="systemctl --user enable --now ${UNIT_NAME}"
  AFTER="default.target"
  REQUIRES=""
else
  UNIT_DIR="/etc/systemd/system"
  ENABLE_CMD="systemctl enable --now ${UNIT_NAME}"
  AFTER="network.target"
  REQUIRES="Requires=${RUNTIME}.service"
fi

mkdir -p "$UNIT_DIR"
UNIT_FILE="${UNIT_DIR}/${UNIT_NAME}.service"

cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=Air-Gap Container: ${CONTAINER_NAME}
After=${AFTER}
${REQUIRES}

[Service]
Type=simple
Restart=always
RestartSec=5s
TimeoutStartSec=30s
TimeoutStopSec=10s

ExecStartPre=-/usr/bin/env ${RUNTIME} stop ${CONTAINER_NAME}
ExecStart=/usr/bin/env ${RUNTIME} start -a ${CONTAINER_NAME}
ExecStop=/usr/bin/env ${RUNTIME} stop ${CONTAINER_NAME}
ExecStopPost=/usr/bin/env ${RUNTIME} wait ${CONTAINER_NAME}

StandardOutput=journal
StandardError=journal
SyslogIdentifier=${UNIT_NAME}

[Install]
WantedBy=multi-user.target
UNIT

echo "Systemd unit written to: $UNIT_FILE"
echo ""
echo "To enable and start:"
echo "  $ENABLE_CMD"
echo ""
echo "To view logs:"
if [[ "$ROOTLESS" == "yes" ]]; then
  echo "  journalctl --user -u ${UNIT_NAME} -f"
else
  echo "  journalctl -u ${UNIT_NAME} -f"
fi
