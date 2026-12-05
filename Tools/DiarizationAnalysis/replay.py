#!/usr/bin/env python3
"""Compile and replay the actual host sources. Output contains private transcript text.

Usage: replay.py RUN TRANSCRIPT_OR_saved DIARIZATION --output PRIVATE_JSON
Requires macOS/Swift. No inference, networking or source-meeting writes.
"""
import argparse
import os
import pathlib
import subprocess
import tempfile
import shutil


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('run')
    p.add_argument('transcript')
    p.add_argument('diarization')
    p.add_argument('--source-minimum-agreement', type=float, default=0.95, help='Calibration override (production: 0.95)')
    p.add_argument('--source-energy', type=pathlib.Path, help='Opt in using an aligned source-energy.json')
    p.add_argument('--intraword-apostrophes', action='store_true', help='Opt in to the isolated word reconstruction candidate')
    p.add_argument('--sentence-turns', action='store_true', help='Opt in to evidence-preserving sentence/turn presentation')
    p.add_argument('--reserve-next-sentence', action='store_true', help='Break at a sentence ending if the next sentence would cross a hard cap')
    p.add_argument('--paragraph-minimum-words', type=int, choices=range(1, 111), metavar='1..110',
                   help='Override only the reading paragraph minimum (default: 40)')
    p.add_argument('--output', required=True, type=pathlib.Path)
    p.add_argument('--keep-executable', type=pathlib.Path, help='Copy the built host replay for further runs')
    a = p.parse_args()
    if a.sentence_turns and a.paragraph_minimum_words is not None:
        p.error('--paragraph-minimum-words applies to the default reading policy')
    root = pathlib.Path(__file__).resolve().parents[2]
    host = root / 'Modules/Transcription/Sources/Transcription'
    with tempfile.TemporaryDirectory(prefix='scribe-host-replay-') as temp:
        temp = pathlib.Path(temp)
        mapping_path = host / 'Import/AudioTimeMapping.swift'
        bundle_path = temp / 'Bundle.swift'
        bundle_path.write_text('import Foundation\nextension Bundle { static var module: Bundle { .main } }\n')
        assembly = (host / 'Jobs/TranscriptAssemblyStageRunner.swift').read_text()
        records_path = temp / 'Records.swift'
        records_path.write_text('import Foundation\n' +
            'public enum TranscriptRunArtifact {' + assembly.split('public enum TranscriptRunArtifact {', 1)[1].split('struct WorkerSpeakerEmbeddingRecord:', 1)[0])
        store = (host / 'Jobs/TranscriptStore.swift').read_text()
        with records_path.open('a') as records:
            records.write('\nstruct FileStamp: Equatable {' + store.split('struct FileStamp: Equatable {', 1)[1])
        review = (host / 'UI/TranscriptReviewPresentation.swift').read_text()
        with records_path.open('a') as records:
            records.write('\npublic extension TranscriptSegment {' + review.split('public extension TranscriptSegment {', 1)[1])
        names = ['ShortTurnVoiceGate', 'SourceEnergyPrior', 'CanonicalTranscriptValidator', 'UnknownFragmentReconciler', 'TranscriptParagraph', 'CanonicalTranscript', 'WorkerASRTranscript', 'TokenTimingReconciler',
                 'SpeakerTurnBuilder', 'TranscriptDisplayGrouper']
        # The standalone harness compiles the necessary ScribeAppCore sources in
        # the same module. Strip only their module imports in temporary copies.
        sources = []
        for name in names:
            source = host / f'Transcript/{name}.swift'
            copy = temp / f'{name}.swift'
            copy.write_text(source.read_text().replace('import ScribeAppCore\n', ''))
            sources.append(str(copy))
        executable = temp / 'replay'
        subprocess.run(['swiftc', '-O', '-module-cache-path', str(temp / 'module-cache'),
                        *sources,
                        str(root / 'Scribe/App/Sources/ScribeAppCore/SourceEnergyTimeline.swift'),
                        str(root / 'Scribe/App/Sources/ScribeAppCore/MeetingAttributionPolicy.swift'),
                        str(root / 'Scribe/App/Sources/ScribeAppCore/JSONValue.swift'),
                        str(root / 'Scribe/App/Sources/ScribeAppCore/ScribeJSONEncoder.swift'),
                        str(mapping_path), str(bundle_path), str(records_path), str(root / 'Tools/DiarizationAnalysis/Replay.swift'),
                        '-o', str(executable)], check=True,
                       env={**os.environ, 'TMPDIR': str(temp)})
        if a.keep_executable:
            shutil.copy2(executable, a.keep_executable)
        with a.output.open('w') as output:
            transcript = '--saved-words' if a.transcript == 'saved' else a.transcript
            paragraph_options = [f'--paragraph-minimum-words={a.paragraph_minimum_words}'] if a.paragraph_minimum_words else []
            if a.reserve_next_sentence:
                paragraph_options.append('--reserve-next-sentence')
            subprocess.run([str(executable), a.run, transcript, a.diarization] + ([str(a.source_energy), str(a.source_minimum_agreement)] if a.source_energy else []) + (['--intraword-apostrophes'] if a.intraword_apostrophes else []) + (['--sentence-turns'] if a.sentence_turns else []) + paragraph_options, stdout=output, check=True)


if __name__ == '__main__':
    main()
