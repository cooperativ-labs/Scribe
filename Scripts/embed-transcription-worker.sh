#!/usr/bin/env bash
# Builds Workers/TranscriptionWorker (or takes a prebuilt one) and copies it,
# with its SwiftPM resource bundle, into the app:
#
#   Contents/Library/Helpers/TranscriptionWorker
#   Contents/Library/Helpers/TranscriptionWorker_TranscriptionWorkerSupport.bundle
#   Contents/Resources/TranscriptionWorker_TranscriptionWorkerSupport.bundle
#
#   Scripts/embed-transcription-worker.sh <Scribe.app> <scratch-path>
#
# SCRIBE_TRANSCRIPTION_WORKER_PATH, when set, names a prebuilt worker to embed
# instead of building one. The worker aborts at launch without its resource
# bundle beside it ("unable to find bundle named
# TranscriptionWorker_TranscriptionWorkerSupport"), and the app reads the
# dictation VAD model from the copy in Contents/Resources.
#
# The caller signs everything with the rest of the bundle: ad hoc in
# Scripts/build-app.sh, Developer ID with the hardened runtime in
# Scripts/package-app.sh.
set -euo pipefail

if (($# != 2)); then
  echo "usage: $(basename "$0") <Scribe.app> <scratch-path>" >&2
  exit 2
fi

app_path="$1"
scratch_path="$2"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
package_path="$repo_root/Workers/TranscriptionWorker"
bundle_name="TranscriptionWorker_TranscriptionWorkerSupport.bundle"

die() { echo "error: $*" >&2; exit 1; }

[[ -d "$app_path/Contents" ]] || die "not an app bundle: $app_path"

if [[ -n "${SCRIBE_TRANSCRIPTION_WORKER_PATH:-}" ]]; then
  [[ -x "$SCRIBE_TRANSCRIPTION_WORKER_PATH" ]] || die "SCRIBE_TRANSCRIPTION_WORKER_PATH is not executable: $SCRIBE_TRANSCRIPTION_WORKER_PATH"
  worker_path="$SCRIBE_TRANSCRIPTION_WORKER_PATH"
else
  echo "Building the transcription helper from its local Swift package (the first build is slow)…"
  swift build --package-path "$package_path" --scratch-path "$scratch_path" --configuration release --arch arm64
  # Ask SwiftPM where it put the binary rather than constructing the path. The
  # layout is a toolchain detail and has already changed once: a build that
  # succeeds and then cannot be found is indistinguishable from one that failed.
  bin_dir="$(swift build --package-path "$package_path" --scratch-path "$scratch_path" --configuration release --arch arm64 --show-bin-path)"
  worker_path="$bin_dir/TranscriptionWorker"
  [[ -x "$worker_path" ]] || die "the helper build did not produce $worker_path"
fi

worker_resources="$(dirname "$worker_path")/$bundle_name"
[[ -d "$worker_resources" ]] || die "the helper's resource bundle is missing beside the worker: $worker_resources"

helpers_dir="$app_path/Contents/Library/Helpers"
mkdir -p "$helpers_dir" "$app_path/Contents/Resources"
ditto "$worker_path" "$helpers_dir/TranscriptionWorker"
ditto "$worker_resources" "$helpers_dir/$bundle_name"
ditto "$worker_resources" "$app_path/Contents/Resources/$bundle_name"
echo "Embedded TranscriptionWorker in $helpers_dir"
