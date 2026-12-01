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
export SDL_VIDEODRIVER=offscreen
echo "--- with fake parec, 8s then SIGTERM"
PATH=/tmp/fakebin:$PATH ./orb --windowed 1280x800 --nowplaying-dir /tmp/empty > live.log 2>&1 &
P=$!; sleep 66; kill -TERM $P; wait $P; echo "exit=$?"; cat live.log; pgrep parec && echo "LEAKED parec" || echo "parec reaped"
echo "--- no parec (retry), 5s"
./orb --windowed 1280x800 > live2.log 2>&1 &
P=$!; sleep 5; kill -TERM $P; wait $P; echo "exit=$?"; cat live2.log
echo "--- no display"
SDL_VIDEODRIVER=kmsdrm ./orb; echo "exit=$?"
