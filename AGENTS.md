# waystep-mixer

WayStep's sound mixer: a Zig 0.17.1 Wayland program built with wstk
(../wstk), in the look of the control centre and the activity monitor.
Licence: GPL-2.0-or-later, like WayStep.

It reaches PipeWire through pipewire-pulse with libpulse (`src/pulse.zig`,
which grew from wstk's `sound.Mixer`). build.zig.zon pins a released
wstk; `zig build --fork=../wstk` builds against the checkout instead.

Test against the private sound server `scripts/capture.sh` starts, never
the desktop's: a scenario that clicks must not run with `SERVER=desktop`,
as it would change the user's real volumes and devices.

## File safety (mandatory)

An earlier run deleted the user's whole home directory with `rm -rf "$TMP/home"`
after a heredoc ended early and left `$TMP` empty. To stop that happening again:

- Every shell script starts with `set -eu`, so an unset variable aborts it.
- Never pass a path built from a variable to `rm -rf` unless the variable is
  guarded: `rm -rf "${TMP:?}/home"`. Prefer `trap 'rm -rf "${TMP:?}"' EXIT`
  right after `TMP=$(mktemp -d ...)`.
- Create temporary directories only with `mktemp -d` under the repository's
  `.amp/in/` or under `/tmp`, and delete only what you created.
- Never write to, or delete anything in, the real `$HOME` outside this
  repository. Run programs with a temporary `HOME` in every test.
- Write multi-line scripts to a file with `create_file` and run the file;
  do not pass long heredocs inline to a shell command.
- Commit often. Unpushed work exists only on this one disk.
