# Benchmark inputs

The current benchmark is the Q4 2026 Tough Leaf meeting. `q4-2026/source.m4a`
(62,132,807 bytes) and `q4-2026/reference.txt` are the supplied recording and
transcript. `reference.json` preserves the transcript's speaker turns as text
rows for the existing evaluation tools. The original transcript includes turn
start times but no end times; the JSON intentionally omits timing rather than
inventing turn boundaries. The transcript is a machine reference, not a
human-adjudicated ground truth. Its turn boundaries are only a proxy for ideal
reading paragraphs. The audio and transcript are intentionally tracked as
requested; run artifacts and results remain local.

See the [production settings, measured results and rollback instructions](../docs/investigations/q4-2026-diarization-grouping.md#production-change-and-rollback) for the promoted meeting pipeline.

## Benchmark current app behavior

Import `q4-2026/source.m4a` into Scribe as a new transcription with automatic
speaker count. Let it finish before editing any labels. Use the resulting run
directory for `RUN` and a private output directory for `OUT`. This audio-only
baseline needs no speaker library, custom vocabulary or recorder sidecar.

```sh
python3 Tools/DiarizationAnalysis/replay.py "$RUN" saved "$RUN/diarization.json" \
  --output "$OUT/replay.json" --keep-executable "$OUT/host-replay"
python3 Tools/DiarizationAnalysis/quality.py score --replay "$OUT/replay.json" \
  --reference benchmark-files/q4-2026/reference.json --output "$OUT/metrics.json"
```

Here `saved` selects word timings produced by **that fresh job**. The scorer
fits one speaker mapping per invocation. When comparing different clusterings,
use the baseline mapping and acoustic correspondence for paired error counts.
The following trial uses the same fresh words and intervals, an 80-word
reading threshold and a lookahead for sentence endings near the hard cap.

```sh
"$OUT/host-replay" "$RUN" --saved-words "$RUN/diarization.json" \
  --paragraph-minimum-words=80 --reserve-next-sentence > "$OUT/paragraph-80.json"
```

The [Q4 experiment and results](../docs/investigations/q4-2026-diarization-grouping.md)
use a fresh transcription of the repository audio.

## Reproduce the historical saved run

The corpus pins the saved Scribe run `FD0F622E-A0AE-4682-907F-480808272655`.
Set a private data directory outside the checkout, then supply that run from the
original meeting archive. The setup checks its canonical transcript hash, copies
only replay inputs, links the repository audio and recreates a 16 kHz mono WAV
with ffmpeg. It refuses to overwrite a previous setup.

```sh
export SCRIBE_BENCHMARK_DATA_DIR="$HOME/Library/Application Support/Scribe/BenchmarkInputs"
benchmark-files/scripts/setup-q4-2026.sh "$HOME/Meeting Transcripts/meeting--recorder-72ab0cce-ffb3-4415-b543-965d3b16d6b8/runs/FD0F622E-A0AE-4682-907F-480808272655"
```

A different saved run must have its canonical hash and path deliberately updated
in `Tools/DiarizationAnalysis/experiments/corpus-v1.json` and the setup and
scoring scripts; do not silently compare it as the pinned baseline. Keep raw
runs, outputs and voice embeddings private.

## Score and compare

```sh
benchmark-files/scripts/score.sh q4-2026
benchmark-files/scripts/score.sh q4-2026 /path/to/candidate-diarization.json
```

This replays production host logic and reports canonical and effective speaker
agreement on exact lexical matches. It uses the saved ASR output, so comparisons
isolate diarization. Outputs are under `$SCRIBE_BENCHMARK_DATA_DIR/results/`.
The quality pipeline also measures lexical coverage, speaker attribution,
reading paragraph counts and paragraph boundary agreement:

```sh
python3 Tools/DiarizationAnalysis/quality.py freeze \
  --corpus Tools/DiarizationAnalysis/experiments/corpus-v1.json \
  --bundle "$SCRIBE_BENCHMARK_DATA_DIR/q4-baseline" \
  --models "$HOME/Library/Application Support/Scribe/Models" \
  --output "$SCRIBE_BENCHMARK_DATA_DIR/q4-quality.json"
```

For `quality.py compare` or `verify`, pass `--lock "$SCRIBE_BENCHMARK_DATA_DIR/q4-quality.json"`; the default lock belongs to the historical corpus.

See [local diarization evaluation](../Tools/DiarizationAnalysis/README.md) for
candidate comparisons, fresh inference, and measurement limitations. Lexical
coverage is not word error rate; speaker agreement is not time-weighted DER.
The pinned saved run predates current host logic: saved and reconstructed words
can differ. The quality report records that drift and freezes current replay, so
interpret comparisons against that replay. The recreated WAV is for new inference,
not a byte-identical copy of the deleted original prepared audio.

The old CAB and latest corpora and their historical reports are not the current
benchmark; prior published findings describe their original inputs.
