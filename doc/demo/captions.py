"""Draw a scene's titles (SCENE-titles.txt) onto SCENE.mkv as captions."""
import subprocess, sys, os
ffmpeg, scene = sys.argv[1], sys.argv[2]
font = "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf"
rows = [l.rstrip("\n").split("\t", 1) for l in open(f"{scene}-titles.txt") if l.strip()]
filters = []
for i, (t, text) in enumerate(rows):
    if not text:
        continue
    a = float(t)
    b = float(rows[i + 1][0]) if i + 1 < len(rows) else 1e9
    fade = 0.35
    alpha = f"if(lt(t,{a}+{fade}),(t-{a})/{fade},if(gt(t,{b}-{fade}),({b}-t)/{fade},1))"
    esc = text.replace("\\", "\\\\").replace(":", "\\:").replace("'", "’")
    filters.append(
        f"drawtext=fontfile={font}:text='{esc}':fontsize=27:fontcolor=white:"
        f"box=1:boxcolor=black@0.62:boxborderw=18|28:x=(w-text_w)/2:y=h-text_h-92:"
        f"enable='between(t,{a},{b})':alpha='{alpha}'")
vf = ",".join(filters) or "null"
subprocess.run([ffmpeg, "-loglevel", "error", "-y", "-i", f"{scene}.mkv", "-vf", vf,
                "-c:v", "libx264rgb", "-preset", "ultrafast", "-crf", "0", f"{scene}-captioned.mkv"], check=True)
