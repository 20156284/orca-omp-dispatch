#!/bin/bash
exec python3 -B "$(dirname "$0")/plan-dispatch.py" "$@"
