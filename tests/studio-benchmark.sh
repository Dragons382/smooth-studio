#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
out="${1:-$PWD/build/studio-benchmark}"
mkdir -p "$out"
frameworks=(-framework Cocoa -framework CoreAudio -framework AudioToolbox -framework ServiceManagement)
xcrun clang -O3 -fobjc-arc "${frameworks[@]}" tests/StudioBenchmark.m -o "$d/studio-bench"
/usr/bin/codesign --force --sign - "$d/studio-bench" >/dev/null 2>&1
for seed in 20261225 984731; do
  "$d/studio-bench" "$seed" > "$d/studio-seed-$seed.csv"
  mv "$d/studio-seed-$seed.csv" "$out/studio-seed-$seed.csv"
done
awk -F, 'FNR>1{n++; counts[$5]++; if($7>0)positive[$5]++; if($10>peak)peak=$10; if($10>.9701)bad++} END{for(e in counts)printf "%s: %d/%d positive matched-target cases\n",e,positive[e],counts[e]; printf "PEAK %.6f; %d rows\n",peak,n; if(n!=192||bad||counts["classic"]!=64||counts["studio_generic"]!=64||counts["studio_mac17_8"]!=64)exit 1}' "$out"/studio-seed-{20261225,984731}.csv
