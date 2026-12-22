#!/bin/sh
# Valkey for `run.sh -s`: kvz's port, nothing written to disk, one thread. valkey-server must be on PATH.
exec valkey-server --port 25556 --bind 127.0.0.1 --save "" --appendonly no >&2 # stdout is for results
