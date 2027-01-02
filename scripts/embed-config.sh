#!/usr/bin/env bash
set -euo pipefail
od -An -v -tu1 "$1" | awk '{
    for (i = 1; i <= NF; i++) printf "%s,", $i
    print ""
} END { print "0" }'
