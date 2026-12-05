#!/bin/zsh
# Restore the selected saved Scribe run into private benchmark storage.
set -euo pipefail
ROOT=${0:A:h:h:h}
DATA=${SCRIBE_BENCHMARK_DATA_DIR:?Set SCRIBE_BENCHMARK_DATA_DIR to a private benchmark directory}
SOURCE_RUN=${1:?usage: setup-q4-2026.sh /path/to/saved/run}
MEETING="$DATA/runs/q4-2026/meeting--q4-2026"
RUN="$MEETING/runs/FD0F622E-A0AE-4682-907F-480808272655"
EXPECTED=a5f0f1abbe5bdfaf62b73d43043620a2e1bf217c5d4f06ca4e3b1143a10a20d2
[[ $(shasum -a 256 "$SOURCE_RUN/canonical-transcript.json" | cut -d ' ' -f 1) == $EXPECTED ]] || { print -u2 'Saved run does not match the pinned Q4 benchmark.'; exit 1; }
[[ ! -e $MEETING ]] || { print -u2 "Destination already exists: $MEETING"; exit 1; }
mkdir -p "$RUN"
cp "$SOURCE_RUN"/{canonical-transcript,diarization,job,prepare,transcript,words,speaker-recognition}.json "$RUN/"
ln -s "$ROOT/benchmark-files/q4-2026/source.m4a" "$MEETING/source.m4a"
# Recreate prepared audio only for inference experiments; replay uses saved JSON.
ffmpeg -nostdin -v error -i "$MEETING/source.m4a" -ac 1 -ar 16000 -c:a pcm_s16le "$RUN/prepared.wav"
print "Benchmark run prepared at $RUN"
