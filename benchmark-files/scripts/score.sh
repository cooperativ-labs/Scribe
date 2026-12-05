#!/bin/zsh
# Score one diarization hypothesis against a benchmark recording's timestamped
# reference, with canonical and effective (reconciled) labels.
#
#   benchmark-files/scripts/score.sh q4-2026                          # saved VBx baseline
#   benchmark-files/scripts/score.sh q4-2026 path/to/diarization.json # candidate engine
#
# ASR words stay fixed (the snapshot's transcript.json), so only the diarizer
# changes. Outputs are transcript-free JSON under benchmark-files/<rec>/results/.
set -euo pipefail

ROOT=${0:A:h:h:h}
RECORDING=${1:?usage: score.sh <recording-id> [diarization.json]}
case $RECORDING in
  q4-2026)
    DATA=${SCRIBE_BENCHMARK_DATA_DIR:?Set SCRIBE_BENCHMARK_DATA_DIR to your private benchmark input directory}
    RUN="$DATA/runs/q4-2026/meeting--q4-2026/runs/FD0F622E-A0AE-4682-907F-480808272655"
    REF="$ROOT/benchmark-files/q4-2026/reference.json"
    OUT="$DATA/results/q4-2026" ;;
  *) print -u2 "Unknown recording: $RECORDING"; exit 2 ;;
esac
[[ -f $RUN/prepared.wav ]] || { print -u2 "Snapshot missing: $RUN (see benchmark-files/README.md)"; exit 1; }
[[ -f $REF ]] || { print -u2 "Reference missing: $REF (see benchmark-files/README.md for recovery instructions)"; exit 1; }
DIARIZATION=${2:-$RUN/diarization.json}
LABEL=${3:-${${DIARIZATION:t}:r}}

mkdir -p "$OUT"
for MODE in canonical effective; do
  python3 "$ROOT/Tools/DiarizationAnalysis/wder.py" "$RUN" \
    --diarization "$DIARIZATION" --transcript "$RUN/transcript.json" --reference "$REF" \
    ${${MODE:#canonical}:+--effective-speakers} --output "$OUT/$LABEL-$MODE.json" >"$OUT/$LABEL-$MODE.log" 2>&1 \
    || { print -u2 "wder.py failed; see $OUT/$LABEL-$MODE.log"; exit 1; }
  python3 -c 'import json,sys; a=json.load(open(sys.argv[1]))["agreement"]
print("%9s: WDER %.3f%%  wrong %.3f%%  unknown %.3f%%  (%d words)" % (sys.argv[2], a["wder_pct"], a["wrong_pct"], a["unknown_pct"], a["scored_words"]))' \
    "$OUT/$LABEL-$MODE.json" $MODE
done
