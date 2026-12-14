#!/usr/bin/env bash
# Emit the tail of a log file as a GitHub Actions annotation, so results are
# readable from the PR "Checks" tab without downloading logs.
# usage: annotate.sh <error|warning|notice> <title> <file> [lines]
set -euo pipefail
level=$1 title=$2 file=$3 n=${4:-80}
body=$(tail -n "$n" "$file" | sed -e 's/%/%25/g' -e 's/\r/%0D/g' | sed ':a;N;$!ba;s/\n/%0A/g')
echo "::${level} title=${title}::${body}"
