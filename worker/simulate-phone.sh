#!/bin/bash
# End-to-end test of the worker as if from the iPhone: uploads a capture folder (4 in parallel,
# sha256 per file, depth/init.ply raw-DEFLATE), starts the job, follows it, downloads model.bsz.
# Usage: simulate-phone.sh <capture dir with images/ depth/ transforms*.json init.ply> <cap-id>
set -euo pipefail
SRC=$1; ID=$2
cd "$(dirname "$0")"
T=$(cat token.txt); H=${BS_URL:-http://127.0.0.1:4733}
put() { # local remote deflate
  local f=$1 r=$2 z=$3 body
  if [ "$z" = 1 ]; then body=$(mktemp); python3 -I -c "import sys,zlib;c=zlib.compressobj(6,zlib.DEFLATED,-15);d=open(sys.argv[1],'rb').read();open(sys.argv[2],'wb').write(c.compress(d)+c.flush())" "$f" "$body"; else body=$f; fi
  local sha; sha=$(shasum -a 256 "$body" | cut -d' ' -f1)
  curl -sf -X PUT -H "Authorization: Bearer $T" -H "X-SHA256: $sha" --data-binary @"$body" "$H/v1/cap/$ID/$r" >/dev/null || { echo "FAIL $r"; exit 1; }
  [ "$z" = 1 ] && rm -f "$body"; true
}
export -f put; export T H ID
S=$(date +%s)
{ for f in "$SRC"/images/*.jpg; do echo "$f images/$(basename "$f") 0"; done
  for f in "$SRC"/depth/*.f16; do echo "$f depth/$(basename "$f")z 1"; done; } | xargs -P 4 -n 3 bash -c 'put "$0" "$1" "$2"'
for f in transforms_val.json; do [ -f "$SRC/$f" ] && put "$SRC/$f" "$f" 0; done
put "$SRC/init.ply" init.plyz 1
put "$SRC/transforms.json" transforms.json 0
U=$(date +%s); echo "upload $((U - S)) s, $(du -shL "$SRC/images" "$SRC/depth" | awk '{print $1}' | paste -sd+ -) raw"
curl -sf -X POST -H "Authorization: Bearer $T" "$H/v1/cap/$ID/done"; echo
while true; do
  st=$(curl -sf -H "Authorization: Bearer $T" "$H/v1/cap/$ID/status"); echo "$(date +%H:%M:%S) $st"
  case "$st" in *'"ready"'*) break;; *'"error"'*) exit 1;; esac; sleep 20
done
curl -sf -H "Authorization: Bearer $T" -o "/tmp/$ID.bsz" "$H/v1/cap/$ID/model.bsz"
echo "total $(( $(date +%s) - S )) s, model $(stat -f %z "/tmp/$ID.bsz") bytes"
