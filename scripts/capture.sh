#!/bin/sh
# Runs the mixer in a headless WayStep against a private PipeWire and
# captures each tab.
#
# Usage: [OUTPUTS=1024x768@2] [TABS="outputs"] [FONT="Sans 16"] [SERVER=desktop] [SCENARIO=script] scripts/capture.sh
#
# The sound server is PipeWire with pipewire-pulse in a runtime folder
# of its own, so the desktop's sound is never touched. It has two outputs
# (Speakers and HDMI, null sinks), an input (Microphone, a virtual
# source), a program playing noise to the Speakers ("Music Player") and
# one recording from the Microphone ("Voice Recorder"); pactl reaches it
# as the mixer does. SERVER=desktop captures the desktop's own sound
# server instead, to see real cards, ports and profiles; nothing is
# changed on it unless a scenario clicks.
#
# OUTPUTS is WayStep's --headless list of outputs (default 1024x768);
# the window opens on the first. TABS names the tabs to capture (default
# all of them). FONT is GTK's font name, which sets the mixer's font and
# so the size of everything in it. SCENARIO is a script run instead of
# the captures, inside WayStep with the server running, given the
# environment below; it writes "ok ..." and "FAIL ..." lines to $OUT.
#
# Needs a built WayStep beside this tree (../waystep/zig-out), a built
# mixer (zig build), pipewire, wireplumber, pipewire-pulse, pactl and
# pacat. Runs
# WayStep with a fresh HOME. Captures go to .amp/in/artifacts/mixer-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
MIXER=$ROOT/zig-out/bin/waystep-mixer

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$MIXER"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	for p in pipewire wireplumber pipewire-pulse pactl pacat; do
		command -v "$p" >/dev/null || { echo "missing $p" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/capture.XXXXXX")
	trap 'kill $(cat "$TMP"/*.pid 2>/dev/null) 2>/dev/null || true; rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home" "$TMP/run"
	chmod 700 "$TMP/run"
	if [ -n "${FONT:-}" ]; then
		mkdir -p "$TMP/home/.config/gtk-3.0"
		printf '[Settings]\ngtk-font-name=%s\n' "$FONT" >"$TMP/home/.config/gtk-3.0/settings.ini"
	fi
	DESKTOP_PULSE=unix:${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/pulse/native
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME PULSE_SERVER PIPEWIRE_REMOTE
	export HOME="$TMP/home" XDG_RUNTIME_DIR="$TMP/run" PULSE_RUNTIME_PATH="$TMP/run/pulse"
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"

	if [ "${SERVER:-}" = desktop ]; then
		export PULSE_SERVER="$DESKTOP_PULSE"
	else
		# The private sound server and what plays and records on it.
		# WirePlumber runs its policy alone, which links streams and keeps the
		# default devices, without the monitors that would take the real
		# sound cards.
		pipewire >"$TMP/pipewire.log" 2>&1 &
		echo $! >"$TMP/pipewire.pid"
		sleep 0.5
		wireplumber --profile policy >"$TMP/wireplumber.log" 2>&1 &
		echo $! >"$TMP/wireplumber.pid"
		pipewire-pulse >"$TMP/pipewire-pulse.log" 2>&1 &
		echo $! >"$TMP/pipewire-pulse.pid"
		i=0
		until pactl info >/dev/null 2>&1; do
			i=$((i + 1))
			[ $i -lt 50 ] || { echo "pipewire-pulse did not start" >&2; tail "$TMP"/pipewire*.log >&2; exit 2; }
			sleep 0.1
		done
		pactl load-module module-null-sink sink_name=speakers 'sink_properties=device.description=Speakers device.icon_name=audio-speakers' >/dev/null
		pactl load-module module-null-sink sink_name=hdmi 'sink_properties=device.description=HDMI device.icon_name=video-display' >/dev/null
		pactl load-module module-null-sink media.class=Audio/Source/Virtual sink_name=mic 'sink_properties=device.description=Microphone device.icon_name=audio-input-microphone' >/dev/null
		pactl set-default-sink speakers
		pactl set-default-source mic
		pactl set-sink-volume speakers 70%
		pactl set-sink-volume hdmi 100%
		pactl set-source-volume mic 85%
		# Noise, which fills the meters; nothing is heard from a null sink.
		pacat --playback -d speakers --format=s16le --rate=48000 --channels=2 --volume=45000 \
			--property=application.name="Music Player" --property=application.icon_name=multimedia-player \
			--property=media.name="Noise for the meters" </dev/urandom >/dev/null 2>&1 &
		echo $! >"$TMP/play.pid"
		pacat --record -d mic --property=application.name="Voice Recorder" \
			--property=application.icon_name=audio-input-microphone >/dev/null 2>&1 &
		echo $! >"$TMP/record.pid"
		sleep 0.5

	fi

	env -u DISPLAY MIX_TMP="$TMP" TABS="${TABS:-}" SCENARIO="${SCENARIO:-}" timeout 120 "$WS/zig-out/bin/waystep" \
		--headless "${OUTPUTS:-1024x768}" --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the captures finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${MIX_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT
export OUT CTL MIXER ART TMP

sleep 0.5
if [ -n "$SCENARIO" ]; then
	sh "$SCENARIO"
	exit 0
fi
for tab in ${TABS:-playback recording outputs inputs configuration}; do
	"$MIXER" --tab "$tab" >"$TMP/mixer-$tab.log" 2>&1 &
	PID=$!
	# Long enough for the lists and for the meters to fill.
	sleep 2
	"$CTL" capture "$ART/mixer-$tab.png" >/dev/null
	if kill -0 "$PID" 2>/dev/null; then
		echo "ok   $tab runs" >>"$OUT"
	else
		echo "FAIL $tab exited early" >>"$OUT"
		cat "$TMP/mixer-$tab.log" >>"$OUT"
	fi
	kill "$PID" 2>/dev/null || true
	wait "$PID" 2>/dev/null || true
	sleep 0.3
done
