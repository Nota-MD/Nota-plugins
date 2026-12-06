#!/usr/bin/env bash
# Compatibility is one part of the shared metadata contract. Keep this entry
# point for existing callers, but do not reimplement JSON/TOML parsing here.
set -euo pipefail
cd "$(dirname "$0")/.."
exec node tools/check-metadata-sync.mjs "$@"
