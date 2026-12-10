#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BRIDGE_MAIL_FIXTURE=1 Packages/MailTransportKit/Scripts/test-loopback.sh
