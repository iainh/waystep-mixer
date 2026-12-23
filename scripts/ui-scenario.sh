#!/bin/sh
# Drives the mixer's controls against capture.sh's private sound server
# and checks with pactl that each reached it:
#
#   SCENARIO=scripts/ui-scenario.sh scripts/capture.sh
#
# Positions are in the window at its default size with the default
# 12-pixel font (OUTPUTS and FONT unset). Captures of the steps go to
# .amp/in/artifacts/mixer-ui-*.png.
set -eu
: "${OUT:?run me through capture.sh}" "${CTL:?}" "${MIXER:?}" "${ART:?}" "${TMP:?}"

check() {
	# check NAME COMMAND...: "ok" when the command succeeds.
	name=$1
	shift
	if "$@" >/dev/null 2>&1; then echo "ok   $name" >>"$OUT"; else echo "FAIL $name" >>"$OUT"; fi
}

# Waits up to two seconds for COMMAND to succeed, as the server answers
# a change a moment later.
settle() {
	i=0
	until "$@" >/dev/null 2>&1; do
		i=$((i + 1))
		[ $i -lt 20 ] || return 1
		sleep 0.1
	done
}

"$MIXER" --tab playback >"$TMP/mixer-ui.log" 2>&1 &
PID=$!
sleep 1.5
set -- $("$CTL" wm geometry)
# The client area: inside the border, under the title bar.
CX=$(($1 + 1))
CY=$(($2 + 21))
at() { "$CTL" motion $((CX + $1)) $((CY + $2)) >/dev/null; }
click() { at "$1" "$2"; "$CTL" button 1 click >/dev/null; sleep 0.3; }
cap() { "$CTL" capture "$ART/mixer-ui-$1.png" >/dev/null; }

stream_field() {
	# The Music Player stream's line for FIELD in pactl's list.
	pactl list sink-inputs | grep -E "^\s*$1:" | head -n 1
}

# Playback: mute the program, then move it to the HDMI output.
click 582 77
check "Mute mutes the program" settle sh -c 'pactl list sink-inputs | grep -q "Mute: yes"'
# The menu opens on the press with the chosen item over the button; the
# release picks the item under the pointer.
at 578 52
"$CTL" button 1 press >/dev/null
sleep 0.3
cap device-menu
at 578 72
"$CTL" button 1 release >/dev/null
HDMI=$(pactl list short sinks | awk '$2 == "hdmi" { print $1 }')
check "the device pop-up moves the program to HDMI" settle sh -c "pactl list short sink-inputs | awk '{ print \$2 }' | grep -qx '$HDMI'"
cap playback

# Output Devices: drag the Speakers' volume from a quarter to a half of
# the track, which is 113 to 518 with a 12-pixel thumb.
click 209 13
TRACK0=$((113 + 6))
SPAN=$((518 - 113 - 12))
at $((TRACK0 + SPAN / 4)) 72
"$CTL" button 1 press >/dev/null
sleep 0.2
check "a press on the track sets 25%" settle sh -c 'pactl get-sink-volume speakers | grep -Eq " 2[4-6]% "'
at $((TRACK0 + SPAN / 2)) 72
sleep 0.2
"$CTL" button 1 release >/dev/null
check "a drag sets 50%" settle sh -c 'pactl get-sink-volume speakers | grep -Eq " (49|50|51)% "'

# HDMI becomes the default output.
click 570 159
check "Default makes HDMI the default output" settle sh -c 'pactl get-default-sink | grep -qx hdmi'

# A change from elsewhere shows: HDMI to 40%.
pactl set-sink-volume hdmi 40%
sleep 0.5
cap outputs

# Allow louder than 100%: saved in the mixer's domain, and the wheel
# then takes the volume past 100%.
click 14 507
check "Allow louder than 100% is saved" settle sh -c "grep -rqs 'AllowLouder = YES' '$HOME/.config' '$HOME/GNUstep'"
pactl set-sink-volume speakers 98%
sleep 0.3
at $((TRACK0 + SPAN / 2)) 72
for _ in 1 2 3 4 5; do "$CTL" button 4 click >/dev/null; done
# Each step is a fiftieth of the slider's 150%. waystepctl's wheel turns
# are 15 units, a step and a half (a notch is 10), so five quick turns
# are 7 steps: 98% + 21%, when each turn adds to the last rather than to
# what the server had said before it.
check "quick turns of the wheel add up past 100%" settle sh -c 'pactl get-sink-volume speakers | grep -Eq " 1(1[89]|20)% "'
sleep 0.3
cap louder

# Levels are measured only while they show: two meters on Output
# Devices, none on Configuration, so no input is listened to there.
# Speakers is idle here, as nothing plays to it any more.
check "Output Devices measures its two outputs" settle sh -c "[ \$(pactl list source-outputs | grep -c 'application.id = \"org.waystep.mixer\"') -eq 2 ]"
click 407 13
check "Configuration measures nothing" settle sh -c "! pactl list source-outputs | grep -q 'application.id = \"org.waystep.mixer\"'"
# Tabs left at once, before the server has answered their meters.
for _ in 1 2 3; do
	for x in 40 125 209 311 407; do
		at $x 13
		"$CTL" button 1 click >/dev/null
	done
done
check "meters of tabs left at once are closed" settle sh -c "sleep 1; ! pactl list source-outputs | grep -q 'application.id = \"org.waystep.mixer\"'"
click 209 13

# The server goes away and comes back: the mixer says so, then reconnects.
kill "$(cat "$TMP/pipewire-pulse.pid")"
sleep 1
cap no-server
check "the mixer outlives its server" kill -0 "$PID"
pipewire-pulse >"$TMP/pipewire-pulse-2.log" 2>&1 &
echo $! >"$TMP/pipewire-pulse.pid"
check "the mixer reconnects on its own" settle sh -c 'sleep 3; pactl list clients | grep -q "application.id = \"org.waystep.mixer\""'
cap reconnected

check "the mixer is still running" kill -0 "$PID"
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
