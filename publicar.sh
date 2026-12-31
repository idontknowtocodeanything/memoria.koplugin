#!/bin/sh
# Rewrites files.txt from the plugin's own files. Run before each commit.
cd "$(dirname "$0")" || exit 1
v=$(sed -n 's/.*version = "\([0-9.]*\)".*/\1/p' _meta.lua)
{ echo "version $v"; for f in *.lua; do echo "$(sha256sum "$f" | cut -d' ' -f1) $(wc -c < "$f" | tr -d ' ') $f"; done; } > files.txt
