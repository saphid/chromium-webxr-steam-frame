#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
shellcheck --severity=warning .github/scripts/*.sh build/*.sh frame/*.sh frame/chromium-xr
python3 -m py_compile frame/*.py
python3 .github/scripts/test-steam-shortcut.py
.github/scripts/smoke-test.sh
