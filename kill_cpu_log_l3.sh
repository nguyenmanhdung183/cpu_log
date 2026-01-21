#!/bin/bash

SCRIPT_NAME="cpu_log_l3.sh"

PIDS=$(pgrep -f "$SCRIPT_NAME")

if [[ -z "$PIDS" ]]; then
    echo "No process $SCRIPT_NAME running"
    exit 0
fi

echo "Killing $SCRIPT_NAME processes:"
for pid in $PIDS; do
    echo " - PID $pid"
    kill -9 "$pid"
done

echo "Done."
