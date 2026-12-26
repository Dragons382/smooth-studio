#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
frameworks=(-framework Cocoa -framework CoreAudio -framework AudioToolbox -framework ServiceManagement)
xcrun clang -O3 -fobjc-arc "${frameworks[@]}" AudioLab.m -o "$d/selftest"
/usr/bin/codesign --force --sign - "$d/selftest" >/dev/null 2>&1
"$d/selftest" --self-test
xcrun clang -O3 -fobjc-arc "${frameworks[@]}" tests/ClarityBenchmark.m -o "$d/clarity"
/usr/bin/codesign --force --sign - "$d/clarity" >/dev/null 2>&1
"$d/clarity" 100 20261225 > "$d/seed1.csv"
"$d/clarity" 100 984731 > "$d/seed2.csv"
awk -F, 'FNR>1{n++; if($5>0)pos++; if($7>peak)peak=$7; if($8<guard)guard=$8} END{printf "CLARITY: %d/%d positive matched target measurements; peak %.6f; worst guard %.3f dB\n",pos,n,peak,guard; if(n!=128||pos!=128||peak>.980001)exit 1}' "$d/seed1.csv" "$d/seed2.csv"

# Exercise the upgraded Studio playback bus with the same fixtures for each engine.
bash tests/studio-benchmark.sh "$d/studio"
