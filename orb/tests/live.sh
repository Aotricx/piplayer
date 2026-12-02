#!/usr/bin/env bash
# Inside orbdev: run the real loop (offscreen driver) with a fake parec; verify audio path, retry, SIGTERM.
cd /tmp || exit 1
read -rd "" -a SDL <<<"$(sdl2-config --cflags --libs)" || true
gcc -O2 -o orb /src/orb.c "${SDL[@]}" -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
mkdir -p fakebin && cat > fakebin/parec <<'PY'
#!/usr/bin/python3
import sys, struct, math, time
sr=48000; t=0; out=sys.stdout.buffer
while True:
    n=960; buf=[]
    for i in range(n):
        x=(t+i)/sr
        k=math.exp(-((x*2)%1)*8)*math.sin(2*math.pi*60*x)*0.5
        buf.append(k+0.1*math.sin(2*math.pi*1000*x)+0.03*math.sin(2*math.pi*6000*x))
    out.write(struct.pack('<%df'%n,*buf)); out.flush(); t+=n; time.sleep(0.02)
PY
chmod +x fakebin/parec
# Is the fake recorder running? (No pgrep in this container; match only a process that IS it, not any
# shell whose command line merely mentions the path.)
recorder_running() {
  local f
  for f in /proc/[0-9]*/cmdline; do
    { tr '\0' ' ' < "$f" | grep -q '^[^ ]*python3 [^ ]*fakebin/parec '; } 2>/dev/null && return 0
  done
  return 1
}
export SDL_VIDEODRIVER=offscreen
echo "--- with fake parec, 66s then SIGTERM"
PATH=/tmp/fakebin:$PATH ./orb --windowed 1280x800 --nowplaying-dir /tmp/empty > live.log 2>&1 &
P=$!; sleep 66
if recorder_running; then echo "recorder running (detector works)"; else echo "FAIL: recorder not seen while the orb runs"; fi
kill -TERM $P; wait $P; echo "exit=$?"; cat live.log
if recorder_running; then echo "FAIL: LEAKED parec"; exit 1; else echo "parec reaped"; fi
echo "--- no parec (retry), 5s"
./orb --windowed 1280x800 > live2.log 2>&1 &
P=$!; sleep 5; kill -TERM $P; wait $P; echo "exit=$?"; cat live2.log
echo "--- no display"
SDL_VIDEODRIVER=kmsdrm ./orb; echo "exit=$?"
