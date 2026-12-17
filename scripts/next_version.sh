#!/bin/bash
set -euo pipefail
case "${1:-}" in
  --current) action=current ;;
  '') action=next ;;
  *) exit 2 ;;
esac
exec python3 "$(dirname "$0")/artifact.py" "$action" 1.0.0
