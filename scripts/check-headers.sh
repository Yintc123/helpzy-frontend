#!/usr/bin/env bash
# Smoke test: verifies BFF security headers are present on responses.
# Spec: docs/specs/foundation/13-security-headers.md
set -euo pipefail

URL="${1:-http://localhost:3000/}"
HEADERS=$(curl -sI "$URL")

REQUIRED=(
  "content-security-policy"
  "x-content-type-options"
  "x-frame-options"
  "referrer-policy"
  "permissions-policy"
  "cross-origin-opener-policy"
  "cross-origin-resource-policy"
)

missing=()
for h in "${REQUIRED[@]}"; do
  if ! echo "$HEADERS" | grep -qi "^$h:"; then
    missing+=("$h")
  fi
done

if [ ${#missing[@]} -gt 0 ]; then
  echo "missing security headers: ${missing[*]}"
  exit 1
fi
echo "all security headers present"
