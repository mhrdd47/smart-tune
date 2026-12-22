#!/usr/bin/env bash
# install.sh - Install smart-tune (tune.sh) as /usr/local/bin/smart-tune
#
# One-line install:
#   curl -fsSL https://raw.githubusercontent.com/mhrdd47/smart-tune/main/install.sh | sudo bash

set -e

URL="https://raw.githubusercontent.com/mhrdd47/smart-tune/main/tune.sh"
DEST="/usr/local/bin/smart-tune"

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root:"
    echo "  curl -fsSL https://raw.githubusercontent.com/mhrdd47/smart-tune/main/install.sh | sudo bash"
    exit 1
fi

echo "Downloading smart-tune from:"
echo "  $URL"

mkdir -p "$(dirname "$DEST")"
curl -fsSL "$URL" -o "$DEST"
chmod +x "$DEST"

echo ""
echo "Installed: $DEST"
echo ""
echo "Next steps:"
echo "  1. Preview first (changes nothing):"
echo "       TUNE_DRY_RUN=1 smart-tune"
echo "  2. Apply:"
echo "       sudo smart-tune"
echo ""
echo "A reboot is recommended after applying, so the service"
echo "file-descriptor limit applies everywhere."
