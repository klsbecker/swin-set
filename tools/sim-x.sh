#!/bin/sh
# Start a private rootful Xwayland on :7 and the Connect IQ simulator inside it,
# so tools/sim.py can screenshot and click (GNOME blocks both on :0).
pgrep -f "Xwayland :7" >/dev/null || { nohup Xwayland :7 -geometry 520x700 -decorate -noreset >/dev/null 2>&1 & sleep 2; }
pgrep -x simulator >/dev/null || DISPLAY=:7 nohup "$HOME/.local/bin/ciq-simulator" >/dev/null 2>&1 &
