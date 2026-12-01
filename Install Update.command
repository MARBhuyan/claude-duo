#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash ./install.sh
printf '\nPress Return to close this window.\n'
read -r
