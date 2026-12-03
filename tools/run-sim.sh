#!/bin/sh
# Build a project folder for fr235, (re)load it in the running simulator.
# Usage: tools/run-sim.sh <project-dir> <prg-name>
set -e
SDK="$(ls -d "$HOME"/.Garmin/ConnectIQ/Sdks/connectiq-sdk-lin-* | sort | tail -1)"
DIR="$1"
NAME="$2"
cd "$DIR"
mkdir -p bin
"$SDK/bin/monkeyc" -d fr235 -f monkey.jungle -o "bin/$NAME.prg" -y "$HOME/garmin/developer_key.der" -w
pkill -f "monkeydo bin/" 2>/dev/null || true
pkill -f MonkeyDoDeux 2>/dev/null || true
sleep 1
nohup "$SDK/bin/monkeydo" "bin/$NAME.prg" fr235 > "bin/$NAME.sim.log" 2>&1 &
sleep 6
