#!/bin/bash
# Usage: train-eval.sh <walkId> <runName> <steps> <maxRes> [maxSplats]
set -u
cd "$(dirname "$0")/.."
W=$1; NAME=$2; STEPS=$3; RES=$4; MAXS=${5:-1000000}
O=$PWD/runs/$NAME; mkdir -p "$O"
S=$(date +%s)
nice -n 10 vendor/brush/target/release/brush-cli "walks/$W/${DS:-ns}" --total-train-iters "$STEPS" --max-resolution "$RES" \
  --max-splats "$MAXS" --eval-every "$STEPS" --eval-save-to-disk --export-every "$STEPS" --export-path "$O" ${EXTRA:-} > "$O/log.txt" 2>&1
RC=$?
echo "$NAME exit $RC secs $(( $(date +%s) - S )) ms/step $(( ( $(date +%s) - S ) * 1000 / STEPS ))"
tools/psnr "$O/eval_$STEPS/images" "walks/$W/ns/images" "$O/compare.jpg" 2>&1 | head -2
head -c 300 "$O/export_$STEPS.ply" | strings | grep "element vertex"
