#!/bin/sh

cli="${ROOKIE_AI_CLI:-}"
unset ROOKIE_AI_CLI

if [ -n "$cli" ]; then
    exe=$(printf '%s\n' "$cli" | awk '{print $1}')
    if command -v "$exe" >/dev/null 2>&1; then
        sh -c "$cli"
    else
        printf "Rookie AI: '%s' not found in PATH.\n" "$exe" >&2
    fi
fi

exec "${SHELL:-/bin/sh}" -i
