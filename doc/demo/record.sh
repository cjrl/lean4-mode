#!/bin/sh
# Record the README's tour (doc/images/tour.gif).
#
# Needs Xvfb, ffmpeg (with x11grab and drawtext), Python 3, Lean, Noto
# Sans, and an Emacs built with
# xwidgets whose init.el loads lean4-mode.  Nothing appears on your
# screen: Emacs runs on a virtual display.
#
#   doc/demo/record.sh
#
# XVFB and FFMPEG name the programs if they are not on PATH.  The tour
# opens a ProofWidgets widget: run `lake build' in doc/demo/cube first,
# or point DEMO_CUBE at a Cube.lean in another project where it is built.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
images=$here/../images
scenes=tour
cube=${DEMO_CUBE:-$here/cube/Cube.lean}
out=$(mktemp -d)
display=:${DEMO_DISPLAY_NUMBER:-99}
ffmpeg=${FFMPEG:-ffmpeg}

"${XVFB:-Xvfb}" "$display" -screen 0 1280x800x24 -nolisten tcp >"$out/xvfb.log" 2>&1 &
xvfb=$!
trap 'kill $xvfb 2>/dev/null; rm -rf "$out"' EXIT
while [ ! -e "/tmp/.X11-unix/X${display#:}" ]; do sleep 0.2; done

DISPLAY=$display DEMO_OUT=$out DEMO_CUBE=$cube DEMO_SCENES=$scenes DEMO_FFMPEG=$ffmpeg \
  emacs -l "$here/record-demos.el" >"$out/emacs.log" 2>&1
if [ -e "$out/error.txt" ]; then
  echo "Recording failed: $(cat "$out/error.txt")" >&2
  exit 1
fi

(cd "$out" && python3 "$here/captions.py" "$ffmpeg" tour)
"$ffmpeg" -loglevel error -y -i "$out/tour-captioned.mkv" \
  -vf "fps=12,split[a][b];[a]palettegen=stats_mode=diff:max_colors=160[p];[b][p]paletteuse=dither=none:diff_mode=rectangle" \
  -loop 0 "$images/tour.gif"
echo doc/images/tour.gif
