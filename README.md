# WayStep Sound Mixer

`waystep-mixer` is WayStep's sound mixer: the volume of each program
playing or recording sound, and of each output and input, with their
levels as they play. It is drawn with WayStep's toolkit in the same look
as the control centre and the activity monitor. The control centre's
Sound page sets the default output and input; the mixer is where
everything else is.

It takes its tabs from pavucontrol and what each row shows from GNOME's
and KDE's sound settings:

| Tab | What it shows |
| --- | --- |
| Playback | Each program playing sound, with its icon and what it plays, its volume, its level, a Mute switch, and the output it plays through, which can be changed while it plays, as KDE's applet moves a program. |
| Recording | Each program recording sound, the same way, with the input it records from. An output's monitor (what it plays) can be chosen as an input here. |
| Output Devices | Each output with its icon, volume, level, Mute switch and balance between left and right, as GNOME's Sound panel has; its port (such as speakers or headphones) when it has several, with the unplugged ones marked; and a Default button that makes it the output programs use unless they choose one. |
| Input Devices | Each input, the same way, without balance. Outputs' monitors are left out. |
| Configuration | Each sound card's profile, such as stereo output, a duplex headset or off. |

The status bar has Allow louder than 100%, GNOME's over-amplification
and KDE's Raise Maximum Volume: the sliders then go to 150%. It is kept
in the mixer's defaults domain (`WaystepMixer`, key `AllowLouder`), as
WayStep keeps its own settings. The bar also names the sound server.

A level meter under each slider shows the loudest sample in each
twenty-fifth of a second, falling back over half a second, on the
slider's own scale: a sound at full scale played at 70% fills the meter
to 70%, under the thumb. The levels come from peak-detecting recording
streams, as pavucontrol's do. The mixer opens them only for the rows on
the tab shown, so a microphone is listened to only while its level is on
screen, and the device stays awake while it is. Programs' meters, and
those of other mixers, are not listed as programs recording.

Every change goes to the sound server at once, and changes made
elsewhere (by the volume keys, another mixer or `pactl`) show at once.
While a slider is dragged it shows where it is dragged to, and quick
turns of the wheel add up, rather than snapping back to what the server
last said. `--tab playback|recording|outputs|inputs|configuration` opens
on a tab; Ctrl+Tab and Ctrl+Shift+Tab change tabs.

It reaches PipeWire through its PulseAudio service (pipewire-pulse) with
libpulse, as GNOME's and KDE's mixers and WayStep's own `waystep-volume`
do, and so works with PulseAudio too. When no sound server answers it
says so, and tries again every three seconds.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep
Toolkit, which `zig build` fetches at the version `build.zig.zon` pins
(`zig build --fork=../wstk` uses a checkout instead). Beyond wstk's
requirements it needs libpulse.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

This installs the program, its desktop entry and its icon, which is
drawn in the style of WayStep's own icons and installs into the hicolor
theme at 64, 128 and 256 pixels.

## Testing

`zig build test` runs the unit tests. `scripts/capture.sh` runs the
mixer in a headless WayStep against a sound server of its own, PipeWire
with pipewire-pulse and WirePlumber's policy alone, which never touches
the desktop's sound cards: two outputs, an input, a program playing
noise and one recording. It captures each tab to `.amp/in/artifacts/`;
`SERVER=desktop` captures the desktop's own server instead, to see real
cards and ports, changing nothing. With `scripts/ui-scenario.sh` it
also clicks and drags the mixer's controls and checks with `pactl` that
each change reached the server: mute, moving a program to another
output, dragging a volume, choosing the default output, going past 100%
with the wheel, closing the meters of a tab left, and reconnecting after
the server restarts.

```sh
SCENARIO=scripts/ui-scenario.sh scripts/capture.sh
```

Both need WayStep built in `../waystep/zig-out`, and pipewire,
pipewire-pulse, wireplumber, pactl and pacat.

Licence: GPL-2.0-or-later, like WayStep, icon included. See `COPYING`.
