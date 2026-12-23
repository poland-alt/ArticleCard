#!/bin/bash
# Keep this trial separate from the standard app and its sandbox.
set -euo pipefail
cd "$(dirname "$0")/.."
ARTICLECARD_PREVIEW=1 scripts/build-app.sh
