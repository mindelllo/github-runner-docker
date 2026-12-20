#!/bin/sh
set -eu

BIN_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
NODE_DIR="$(dirname -- "${BIN_DIR}")"

if [ -f /etc/alpine-release ]; then
    if [ -x "${NODE_DIR}_alpine/bin/node" ]; then
        exec "${NODE_DIR}_alpine/bin/node" "$@"
    fi
    if [ -x /usr/bin/node ]; then
        exec /usr/bin/node "$@"
    fi
fi

exec "${BIN_DIR}/node.glibc" "$@"
