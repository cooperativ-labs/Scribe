# Benchmark files

Reusable scripts and corpus metadata for local diarization and ASR benchmarking.
Meeting references and snapshots are private local inputs and are not tracked.
Set `SCRIBE_BENCHMARK_DATA_DIR` to a private directory containing `references/`
and `runs/`; corpus-v1 paths are resolved relative to it.

| Recording | Speakers | Length | Private references | Private snapshot |
|---|---:|---:|---|---|
| `cab` | 9 | 1 h 57 m | `references/cab/` | `runs/cab/meeting--cecb678e…/runs/C465C5EC…` |
| `latest` | 2 | — | `references/latest/` | `runs/latest/meeting--68b03b5a…/runs/487F2364…` |

The private reference JSON files were removed from Git in commit `3b68e68`
alongside an unrelated feature. Recover the exact prior copies into private
storage (never the repository) with, for example:

```sh
export SCRIBE_BENCHMARK_DATA_DIR="$HOME/Library/Application Support/Scribe/BenchmarkInputs"
mkdir -p "$SCRIBE_BENCHMARK_DATA_DIR/references/cab" "$SCRIBE_BENCHMARK_DATA_DIR/references/latest"
git show '3b68e68^:benchmark-files/CAB/BENCHMARK CALL - Transcrpt segments.json' > "$SCRIBE_BENCHMARK_DATA_DIR/references/cab/BENCHMARK CALL - Transcrpt segments.json"
git show '3b68e68^:benchmark-files/CAB/BENCHMARK CALL - Paragraphs.json' > "$SCRIBE_BENCHMARK_DATA_DIR/references/cab/BENCHMARK CALL - Paragraphs.json"
git show '3b68e68^:benchmark-files/Jake <> Neah/GroundTruth - Segements.json' > "$SCRIBE_BENCHMARK_DATA_DIR/references/latest/GroundTruth - Segements.json"
git show '3b68e68^:benchmark-files/Jake <> Neah/GroundTruth - paragraph.json' > "$SCRIBE_BENCHMARK_DATA_DIR/references/latest/GroundTruth - paragraph.json"
```

Place each frozen run at the path shown in the table. To recover a run from an
older meeting archive, follow the snapshot restoration instructions below and
copy it into `runs/cab/` or `runs/latest/` with the full path above. The corpus
checks canonical transcript and reference hashes, so edited or reprocessed
inputs fail validation.

## Scoring

```sh
benchmark-files/scripts/score.sh cab                            # saved VBx baseline
benchmark-files/scripts/score.sh cab /path/to/candidate.json     # another diarizer
```

`score.sh` requires `SCRIBE_BENCHMARK_DATA_DIR` and keeps the snapshot's ASR
`transcript.json` fixed, so only the diarizer changes. It runs `wder.py` in
canonical and effective label modes and writes transcript-free JSON to
`$SCRIBE_BENCHMARK_DATA_DIR/results/cab/`. `replay.py` gives `swiftc` a valid
temporary directory even when the caller inherited a stale session `TMPDIR`.

VBx baseline, FluidAudio 0.15.7, scored 2026-09-24:

| Labels | WDER | Wrong speaker | Unknown |
|---|---:|---:|---:|
| Canonical | 4.685% | 0.513% | 4.172% |
| Effective | 1.888% | 0.585% | 1.303% |

Both rows cover 19,488 scored words. Diarization took 65.8 s for 7,021 s of audio
(about 107× real time). Details are in
`docs/investigations/diarization-1049-nemotron3.md`.

## Candidate engines that emit RTTM

`scripts/rttm_to_diarization.py` converts RTTM into the worker's
`diarization.json`. It names speakers `speaker_N` by first appearance, derives
`overlapsAnotherSpeaker`, and records `engine.runtimeRevision`. RTTM has no
quality scores, so every interval gets `qualityScore: 1`.

A round trip of VBx's own intervals (worker JSON → RTTM → converter) scores
canonical 4.680% instead of 4.685%, a 1-word difference from quality scores, and
identical effective scores. Treat differences under about 0.01 pp as noise.

Nemotron 3, once a FluidAudio release contains PR #952:

```sh
REC="$SCRIBE_BENCHMARK_DATA_DIR/runs/cab/meeting--cecb678e89d2e0bc89c9687e1c980d5b/runs/C465C5EC-6EFF-4C43-A472-2EB2367BFA78"
fluidaudiocli nemotron3-diarize "$REC/prepared.wav" --variant offline --output "$SCRIBE_BENCHMARK_DATA_DIR/results/cab/nemotron3-offline.rttm"
benchmark-files/scripts/rttm_to_diarization.py "$SCRIBE_BENCHMARK_DATA_DIR/results/cab/nemotron3-offline.rttm" \
  --output "$SCRIBE_BENCHMARK_DATA_DIR/results/cab/nemotron3-offline.json" \
  --runtime "FluidAudio <tag> nemotron3 offline" --revision <fluidaudio-sha> --source-duration 7021.027
benchmark-files/scripts/score.sh cab "$SCRIBE_BENCHMARK_DATA_DIR/results/cab/nemotron3-offline.json"
```

## Restoring or adding a snapshot

The app removes the prepared WAV from completed runs once it verifies the
retained source. Keep frozen benchmark snapshots in this directory. For new
diagnostic captures that need the exact prepared WAV, run the worker directly
with a private output directory as described in the
[worker protocol](../Workers/TranscriptionWorker/PROTOCOL.md).

The former `CAB/snapshot-manifest.json` can be recovered from the parent of
commit `3b68e68`. To restore
from an older app run that still has the WAV, use APFS clones (`cp -c`) and verify
the hashes:

```sh
MEETINGS=${SCRIBE_MEETINGS_DIR:-"$HOME/Meeting Transcripts"}
M="$MEETINGS/meeting--cecb678e89d2e0bc89c9687e1c980d5b"
D="$SCRIBE_BENCHMARK_DATA_DIR/runs/cab/meeting--cecb678e89d2e0bc89c9687e1c980d5b"
mkdir -p "$D/runs/C465C5EC-6EFF-4C43-A472-2EB2367BFA78"
cp -c "$M/source.mp4" "$M/import.json" "$D/"
cp -c "$M"/runs/C465C5EC-6EFF-4C43-A472-2EB2367BFA78/{canonical-transcript,diarization,job,prepare,transcript,words,speaker-recognition}.json \
      "$M/runs/C465C5EC-6EFF-4C43-A472-2EB2367BFA78/prepared.wav" "$D/runs/C465C5EC-6EFF-4C43-A472-2EB2367BFA78/"
```

`embeddings.json` (voiceprints) is left out on purpose because replay does not
need it. For a new recording, keep references under
`$SCRIBE_BENCHMARK_DATA_DIR/references/<name>/` and the snapshot under
`$SCRIBE_BENCHMARK_DATA_DIR/runs/<name>/meeting--<id>/`. Then add a
`corpus-v1.json` entry (and a `score.sh` case when scoring through that wrapper).
