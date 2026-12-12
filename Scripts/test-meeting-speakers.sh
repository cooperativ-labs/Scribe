#!/bin/bash
# Opt-in local model check. Requires macOS speech voices and the installed worker models.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/speaker-check.XXXXXXXX")
worker=Workers/TranscriptionWorker
swift build --package-path "$worker" --product TranscriptionWorker
swift build --package-path "$worker" --product DiarizationBenchmark
# Keep the similar-voice cases as probes alongside the distinct-voice regression check.
voices=(Samantha Daniel Karen Rishi Moira Tessa)
slot=15
scenario=${1:-distinct}
case "$scenario" in
  distinct) ;;
  alternate) voices[2]=Fred ;;
  short) ;;
  long) slot=30 ;;
  *) echo "usage: $0 [distinct|short|long|alternate]" >&2; exit 2 ;;
esac
echo "Synthetic fixture: $work ($scenario)"
lines=(
  "The team met on Monday to review the last three chapters. We agreed to finish the diagrams before sending the book to the printer."
  "There are two trains leaving the station this afternoon. I suggest we take the earlier one so that we can walk along the river."
  "Our garden is full of bright yellow flowers this spring. The children have been watering the plants every morning before school."
  "Please send the updated schedule to everyone in the office. We should leave enough time for questions at the end of the session."
  "The library is opening a new reading room next week. It has tall windows and a wonderful view of the mountains across the valley."
)
for i in "${!voices[@]}"; do
  if [[ $i != 4 ]]; then
    say -v "${voices[i]}" -o "$work/reference.aiff" "Last summer we rented a small house on the coast. Every morning we would walk down to the beach and watch the fishing boats return to the harbour. In the evenings we made dinner together and listened to music on the radio."
    afconvert -f WAVE -d LEI16@16000 "$work/reference.aiff" "$work/reference.wav"
    "$worker/.build/debug/DiarizationBenchmark" --manifest "$worker/model_manifest.json" --models "$worker/models" --audio "$work/reference.wav" > "$work/$i.json"
  fi
  if [[ $i != 5 ]]; then
    text=${lines[i]}
    if [[ $slot == 30 ]]; then
      text="$text ${lines[(i+1)%5]} ${lines[(i+2)%5]}"
    fi
    say -v "${voices[i]}" -o "$work/$i.aiff" "$text"
    afconvert -f WAVE -d LEI16@16000 "$work/$i.aiff" "$work/$i.wav"
  fi
done
python3 - "$work" "$slot" "$scenario" <<'PY'
import sys, wave
from pathlib import Path
root = Path(sys.argv[1])
slot = int(sys.argv[2])
with wave.open(str(root/'meeting.wav'), 'wb') as out:
    out.setparams((1, 2, 16000, 0, 'NONE', ''))
    for i in list(range(5)) * (3 if sys.argv[3] == "distinct" else 1):
        with wave.open(str(root/f'{i}.wav'), 'rb') as clip:
            assert clip.getparams()[:3] == (1, 2, 16000)
            frames = clip.readframes(clip.getnframes())
            assert len(frames) < slot * 32000
            out.writeframes(frames.ljust(slot * 32000, b'\0'))
PY
SCRIBE_SPEAKER_CASE="$scenario" SCRIBE_SPEAKER_FIXTURE="$work" swift test --package-path Modules/Transcription --filter testFiveSpeaking
