#!/usr/bin/env bash
# Inside orbdev container (repo at /src): ASan/UBSan build, garbage now-playing files, must not crash.
set -e
cd /tmp || exit 1
read -rd "" -a SDL <<<"$(sdl2-config --cflags --libs)" || true
gcc -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer -o orb_asan /src/orb.c "${SDL[@]}" -lSDL2_ttf -lSDL2_image -lGLESv2 -lm
export ASAN_OPTIONS=detect_leaks=0 UBSAN_OPTIONS=halt_on_error=1
rm -rf fz && mkdir -p fz
python3 - <<'PY'
import os, random, json
random.seed(7)
d = "/tmp/fz"
def w(n, b): open(f"{d}/nowplaying-{n}.json", "wb").write(b)
cases = {
 "empty": b"", "brace": b"{", "nul": b"\0\0\0", "arr": b"[1,2,3]", "str": b'"x"',
 "unterminated": b'{"state":"playing","title":"abc', "badesc": b'{"state":"playing","title":"a\\qb"}',
 "surrog": b'{"state":"playing","title":"\\ud800\\u0041\\udc00","artist":"\\ud83d\\ude00"}',
 "badutf8": b'{"state":"playing","title":"\xff\xfe\xc0\x80\xe2\x28\xa1 \xf0\x9f","artist":"\xed\xa0\x80"}',
 "deep": b'{"state":"playing","x":' + b"["*5000 + b"]"*5000 + b"}",
 "deepobj": b'{"state":"playing","x":' + b'{"a":'*3000 + b"1" + b"}"*3000 + b"}",
 "hugestr": b'{"state":"playing","title":"' + b"A"*60000 + b'"}',
 "toobig": b'{"state":"playing","title":"' + b"B"*200000 + b'"}',
 "numeric": b'{"state":"playing","updated":1e999,"title":"n"}',
 "updstr": b'{"state":"playing","updated":"soon","title":"s"}',
 "badart": b'{"state":"playing","title":"art","art":"/etc/passwd"}',
 "artdir": b'{"state":"playing","title":"art","art":"/tmp"}',
 "arthuge": b'{"state":"playing","title":"art","art":"' + b"/"*2000 + b'"}',
 "ctrl": b'{"state":"playing","title":"a\x01\x02\n\tb"}',
 "trunc_utf": b'{"state":"playing","title":"' + "é".encode()*600 + b'"}',
 "cjklong": ('{"state":"playing","title":"'+"星屑の帰り道"*100+'","artist":"'+"x"*500+'"}').encode(),
 "trailing": b'{"state":"playing","title":"t"}garbage{{{',
 "dupkeys": b'{"state":"playing","state":"paused","title":1,"artist":null,"art":[]}',
}
for k,v in cases.items(): w(k, v)
for i in range(300):
    n = random.randint(0, 400)
    base = b'{"source":"cast","state":"playing","title":"Hi \\u00e9","artist":"A","art":"","updated":12.5}'
    b = bytearray(base if random.random()<.7 else os.urandom(n))
    for _ in range(random.randint(0,6)):
        if b: b[random.randrange(len(b))] = random.randrange(256)
    w(f"r{i}", bytes(b))
os.symlink("/dev/zero", f"{d}/nowplaying-zero.json")
os.mkfifo(f"{d}/nowplaying-fifo.json")
os.mkdir(f"{d}/nowplaying-dir.json")
PY
# real jpeg-ish garbage art
printf '\xff\xd8\xff\xe0garbage' > /tmp/fz/bad.jpg
printf '{"state":"playing","title":"badjpg","art":"/tmp/fz/bad.jpg","updated":99999999999}' > /tmp/fz/nowplaying-zz.json
./orb_asan --snapshot /tmp/fz.png --frames 30 --fake-audio --nowplaying-dir /tmp/fz
echo "FUZZ OK (all cases polled)"
# pairing-code garbage: must render the hint (idle >5s) without faults
python3 - <<'PY'
import subprocess, os
cases=[b"", b"\n\n", b"YouTube: abc\n", b"x"*70000, b"1:2:3\n\xff\xfe", b"YouTube: 12345678901234567890123\n",
       b"a: 123456789012\nb: zzz\n", b"\0"*100, b"YouTube: 123456789012\nYouTube Music: 98765432109\n", b"::::\n"*500]
os.makedirs("/tmp/fzc", exist_ok=True)
for i,g in enumerate(cases):
    open("/tmp/fzc/cast-pairing-code.txt","wb").write(g)
    r=subprocess.run(["./orb_asan","--snapshot","/tmp/fzc.png","--frames","420","--no-audio","--windowed","640x400","--nowplaying-dir","/tmp/fzc"],capture_output=True)
    assert r.returncode==0, (i, r.stderr[-500:])
print("CODE FUZZ OK")
PY
# sources.json / input.json garbage: the idle panel must render without faults (ASan/UBSan)
python3 - <<'PY'
import subprocess, os
junk = [b"", b"{", b"\0"*50, b'{"youtube":', b'{"youtube" true}', b'{"youtube":tru', b'{"keyboard":true' + b" "*5000,
        b'"youtube":true,"youtube":false', b"x"*70000, b'{"browser":true,"keyboard":"yes"}', b"\xff\xfe"*400,
        b'{"spotify":  \n\t true , "upnp":false}', b'["youtube",true]']
os.makedirs("/tmp/fzs", exist_ok=True)
base = ["./orb_asan", "--snapshot", "/tmp/fzs.png", "--frames", "420", "--no-audio", "--windowed", "640x400", "--nowplaying-dir", "/tmp/fzs"]
open("/tmp/fzs/cast-pairing-code.txt", "wb").write(b"YouTube: 123456789012\n")
for i, j in enumerate(junk):
    for n in ("sources.json", "input.json"):
        open("/tmp/fzs/" + n, "wb").write(j)
    r = subprocess.run(base, capture_output=True, env=dict(os.environ, PIPLAYER_NAME="N" * 100 + "夜"))
    assert r.returncode == 0, (i, r.stderr[-500:])
# every source on + hostile device names: truncation path, no overflow
open("/tmp/fzs/sources.json", "w").write('{"youtube":true,"spotify":true,"airplay":true,"bluetooth":true,"upnp":true,"browser":true}')
open("/tmp/fzs/input.json", "w").write('{"keyboard":true}')
for nm in ("A" * 100, "星屑の帰り道" * 30, "x\ty\x01z", " "):
    r = subprocess.run(base, capture_output=True, env=dict(os.environ, PIPLAYER_NAME=nm))
    assert r.returncode == 0, (nm, r.stderr[-500:])
print("SOURCES FUZZ OK")
PY
# one more: each file alone
for f in $(ls /tmp/fz/nowplaying-*.json | head -40); do
  [ -f "$f" ] || continue
  mkdir -p /tmp/fz1 && rm -f /tmp/fz1/* && cp "$f" /tmp/fz1/
  ./orb_asan --snapshot /tmp/fz1.png --frames 4 --fake-audio --nowplaying-dir /tmp/fz1 >/dev/null || { echo "FAIL on $f"; exit 1; }
done
echo "FUZZ INDIVIDUAL OK"
