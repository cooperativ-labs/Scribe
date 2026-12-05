# Q4 meeting benchmark, 5 December 2026

## Production change and rollback

On 5 December 2026 Scribe introduced the meeting profile `parakeet-v3-short-turn-voice-v1` for newly recorded meetings, audio imports and **Retranscribe…**. Previous runs keep their original profile. Dictation and voice enrollment use their existing paths.

| Setting | Previous profile | New profile |
|---|---|---|
| Diarization embedding preparation | 1.0 seconds | 1.0 seconds |
| Output reconstruction | 1.0 seconds | 0.75 seconds, paired with a 1.0-second control on the same prepared embeddings |
| Previously unknown words | Existing reconciliation | Require a median cosine advantage of at least 0.20 for the new label; abstain without supporting evidence |
| Reading paragraph minimum | 40 words | 80 words with next-sentence lookahead |
| Hard paragraph limits | 110 words / 60 seconds | 110 words / 60 seconds |

The host gates each word after reconciliation and can split a segment when only part of it passes. A version marker in the canonical transcript selects the reading policy and prevents a legacy review-time repair from relabelling abstentions. The worker checkpoint stores control intervals and per-window similarity margins. It keeps chunk voice vectors inside the worker.

**Fresh production-path verification.** The new worker and host processed the repository audio from scratch. Replay reproduced all 1,703 saved segments exactly. Across the same 21,295 aligned tokens, the original profile had 395 wrong and 209 unknown; the new profile had 400 wrong and 124 unknown. All 80 additional correct and five additional wrong assignments came from previously unknown words. Reading paragraphs fell from 674 to 568. Within three tokens, boundary matches rose from 169 to 170 of 274, precision rose from 25.1% to 30.0%, recall from 61.7% to 62.0%, and F1 from 35.7% to 40.4%. This measures agreement on one meeting.

**Compare runs.** After deployment, open a retained recording in Scribe, select **Retranscribe…**, and confirm. This creates a separate run using the current profile and speaker-count setting. The existing run and its edits remain available on disk. Choosing **Reprocess** with a speaker count carries forward the selected run’s original profile. Look for `processing_options.meeting_attribution_policy` in the new canonical transcript to identify the promoted path.

**Restore the previous pipeline.** Quit Scribe, run the following command and reopen it. New recordings, imports and **Retranscribe…** will use the legacy profile. Historical outputs retain their recorded interpretation. A second full Q4 job using the new worker with the legacy profile reproduced the original host replay byte for byte, including word labels and paragraph boundaries.

```sh
defaults write com.scribe.app ScribeUseLegacyMeetingPipeline -bool true
```

To select the promoted pipeline again, quit Scribe, remove the override and reopen it.

```sh
defaults delete com.scribe.app ScribeUseLegacyMeetingPipeline
```

The sections below describe the development runs that led to this change.

## Fresh baseline

The production transcription coordinator imported the repository’s 2 h 6 min audio into an empty store. The installed Scribe worker prepared the audio, ran Parakeet ASR and FluidAudio VBx, and extracted speaker embeddings. Current host code reconciled timings and assembled the transcript. Automatic speaker count found seven clusters. The Fireflies reference names eight speakers.

This was a plain audio import with an empty vocabulary, no enrolled identities and no recorder source-energy sidecar. The resulting revision-1 transcript had zero manual assignments. Host replay reproduced all 1,696 segments, including their text, word timings, speaker assignments, overlap and inference evidence. The archived Scribe transcript has manual corrections and was excluded from these scores.

| Baseline measure | Result |
|---|---:|
| Exact lexical matches | 21,295 of 22,090 reference tokens (96.40%) |
| Coverage of Scribe output | 21,295 of 23,654 tokens (90.03%) |
| Canonical attribution | 344 wrong + 822 unknown (5.48%) |
| Effective attribution after reconciliation | 395 wrong + 209 unknown (2.84%) |
| Reading paragraphs / machine-reference turns | 674 / 275 |
| Exact boundary precision / recall / F1 | 18.3% / 44.9% / 26.0% |
| Within three reference tokens | 25.1% / 61.7% / 35.7% |

Speaker percentages use only the exactly aligned tokens. Unknowns count as disagreements. Scores measure agreement with a machine reference. Of 673 predicted boundaries, 183 began on an unaligned token and counted as unmatched. The reference has a 1,506-token turn, so matching every reference turn would make an unsuitable reading target.

## Speaker count

A fresh diarizer run forced eight speakers on the same prepared WAV and ASR words. Even allowing the eight clusters their own best one-to-one mapping to the reference, disagreements rose from 604 to 2,497 (2.84% to 11.73%). With the baseline mapping and acoustic correspondence, there were 2,507 disagreements and 1,905 previously correct tokens regressed. The exact-count run split a heavily represented voice across clusters. Keep automatic count for this meeting.

## Retaining short speaker turns

The output-only sweep reused the 1.0-second embedding preparation and lowered only the minimum diarization interval retained during reconstruction. The 1.0-second control reproduced the fresh worker’s 953 intervals exactly. All five output floors retained the same chunk embeddings and cluster assignments. The baseline speaker mapping was fitted once and carried forward by cluster identity. Independent optimal mappings gave the same disagreement counts.

| Output floor | Intervals | Wrong | Unknown | Wrong + unknown | Previously correct → disagreement | Paragraphs at default grouping | Boundary F1 ±3 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1.0 s | 953 | 395 | 209 | 2.84% | — | 674 | 35.7% |
| **0.75 s** | **1,018** | **424** | **95** | **2.44%** | **0** | **631** | **36.9%** |
| 0.5 s | 1,146 | 438 | 47 | 2.28% | 8 | 610 | 36.4% |
| 0.25 s | 1,279 | 447 | 24 | 2.21% | 11 | 645 | 34.9% |
| 0 s | 1,431 | 454 | 24 | 2.24% | 16 | 675 | 33.9% |

**Try 0.75 s first.** Of the 114 previously unknown tokens that gained a label, 85 agreed with the reference and 29 disagreed. Every previously correct token stayed correct. A 0.25-second floor minimized the total number of disagreements, but introduced 11 disagreements on previously correct tokens and reduced boundary F1.

For a listening check of the 0.75-second result, start with 01:46:07.7–01:46:13.0 and 00:01:23.8–00:01:28.8, where five and three newly labelled tokens respectively disagree with the reference. At 01:07:22.0–01:07:29.4 and 00:21:26.3–00:21:32.0, six and five newly labelled tokens agree. These are source-audio offsets with two seconds of context on each side, selected by contiguous changed-token count. They have not been adjudicated by listening.

Separately lowering both the preparation and output floors to 0.5 seconds yielded identical chunk evidence, intervals and scores to the output-only 0.5-second trial on this recording.

A separate trial filled unoccupied gaps of up to 0.5 or 1 second between consecutive non-overlapping intervals belonging to the same speaker. This reduced canonical unknowns but changed zero effective labels. The existing reconciliation already recovered those assignments.

## Reading paragraphs

The minimum controls when a sentence ending may close a paragraph during the same speaker’s turn. The hard caps stayed at 110 words and 60 seconds. The lookahead variant checks whether the next sentence would cross a hard cap and breaks at the preceding sentence ending when it can. It stops looking at a change of speaker, overlap state or hard pause. This option is available for benchmark replay and defaults off.

| Minimum words / policy | Paragraphs | Matched boundaries ±3 | Precision | Recall | F1 | Within-turn breaks without terminal punctuation¹ |
|---|---:|---:|---:|---:|---:|---:|
| 40, current | 674 | 169 | 25.1% | 61.7% | 35.7% | 33 |
| 60 | 607 | 167 | 27.6% | 60.9% | 38.0% | 51 |
| 80 | 589 | 167 | 28.4% | 60.9% | 38.7% | 64 |
| 100 | 580 | 169 | 29.2% | 61.7% | 39.6% | 76 |
| 60 with lookahead | 617 | 167 | 27.1% | 60.9% | 37.5% | 29 |
| **80 with lookahead** | **601** | **167** | **27.8%** | **60.9%** | **38.2%** | **29** |

¹ Adjacent main rows with the same known effective speaker and no overlap on either side, where the preceding source segment lacks a trailing period, question mark or exclamation mark after stripping closing quotes. This is a punctuation diagnostic. It does not evaluate readability by listening or reading.

The 80-word lookahead removed 91 breaks and added 18 elsewhere, a net reduction of 73. It retained 167 of 274 reference breaks within tolerance (two fewer than baseline), and reduced the punctuation diagnostic from 33 to 29. Every source word, its timing and its attribution were preserved. Simply raising the minimum to 100 scored higher against the turn proxy but more than doubled the punctuation diagnostic.

## Combined result

With an **output floor of 0.75 seconds and an 80-word minimum with sentence lookahead**, effective disagreement fell from 604 to 519 of 21,295 aligned tokens, a 14.1% relative reduction. Main paragraphs fell from 674 to 563, with zero asides in either version. Boundary precision rose from 25.1% to 29.7%, recall moved from 61.7% to 60.9%, and F1 rose from 35.7% to 40.0%. The within-turn punctuation diagnostic was 34 versus 33. All input words, their timings and source-segment coverage were conserved in each replay.

With the same paragraph policy, 0.5 seconds yielded 485 attribution disagreements and boundary F1 of 39.6%; 0.25 seconds yielded 471 and 37.7%. The recommendation balances newly wrong labels, missed speaker turns and reading fragmentation. All three are development results on the same meeting.

## Can Scribe reject the wrong short-turn labels?

This follow-up used Fireflies participant labels as the speaker reference. It replayed the same fresh, unedited word timings and kept the baseline speaker mapping fixed. The 0.75-second trial assigned labels to 163 previously unknown Scribe words. Exact lexical alignment provided 114 reference tokens for scoring those changes. Each gate abstained on rejected assignments. Paragraph grouping was outside this attribution-only experiment.

| Acceptance rule | Correct labels kept (of 85) | Wrong labels prevented (of 29) | Whole-meeting wrong | Whole-meeting unknown |
|---|---:|---:|---:|---:|
| Original 1.0-second baseline | 0 | 29 | 395 | 209 |
| 0.75 seconds, accept all | 85 | 0 | 424 | 95 |
| Assigned speaker covers ≥50% of the word | 61 | 5 | 419 | 124 |
| Assigned speaker covers the whole word | 38 | 17 | 407 | 159 |
| Voice similarity margin ≥0.10 | 80 | 22 | 402 | 122 |
| **Voice similarity margin ≥0.20** | **80** | **24** | **400** | **124** |
| Voice similarity margin ≥0.30 | 67 | 25 | 399 | 138 |

No competing speaker interval overlapped any of the 114 scored words. Consequently the assigned speaker’s coverage and its coverage advantage over the runner-up were identical. Even complete coverage accepted 12 wrong labels.

For voice evidence, take every cached speaker-track embedding whose time span contains the word midpoint. For each vector, calculate its cosine similarity to the proposed speaker centroid minus its highest similarity to any other centroid. Accept the word if the median difference meets the threshold. Abstain when there is no covering embedding. These vectors summarize speech across windows and the centroids come from the same meeting. This experiment used cached vectors from the benchmark worker and did not measure production extraction or storage costs.

At 0.20, 80 of 85 accepted reference tokens were correct (94.1%), up from 85 of 114 (74.6%). The rule sent 24 wrong and five correct assignments back to unknown. Whole-meeting disagreement was 524 of 21,295 (2.46%), compared with 519 for the ungated trial and 604 for the original baseline. The first chronological half kept 34 of 34 correct and four of 22 wrong assignments. The second kept 46 of 51 correct and one of seven wrong assignments. Both halves contributed to threshold selection. Validate the frozen 0.20 rule on an independent meeting before enabling it in the app.

Reproduce the sweep with `Tools/DiarizationAnalysis/short_turn_gates.py`. Supply the fresh baseline replay, candidate replay, 1.0-second control variant, 0.75-second variant and Q4 reference using `--baseline`, `--candidate`, `--control-variant`, `--variant` and `--reference`.

## Hill-climbing sequence

1. **Keep the words fixed while tuning speaker attribution.** Track wrong and unknown counts separately, as well as newly correct and newly incorrect assignments on the same tokens. Inspect short interjections, overlaps and the least-represented speakers. Additional independent knobs include the clustering threshold (currently 0.6), overlap exclusion during embedding and the same-speaker gap threshold. Keep these fixed while sweeping output length. One reference speaker accounts for 195 aligned tokens and has no baseline cluster mapped to them. Determine by listening whether those rows are consistently one voice before tuning for an eighth cluster.
2. **Test paragraph policy independently.** Use 80 with sentence lookahead as the first reading candidate. Compare it blind against the current view on the same passages, especially where a paragraph moves mid-sentence or the speaker changes. The next knobs are the 1.5-second sentence pause, 2.5-second hard pause and 110-word/60-second caps. Change one at a time. Track sentence cuts, very short paragraphs, long paragraphs and missed speaker turns alongside boundary F1.
3. **Validate the combination on other meetings.** Freeze each meeting’s fresh words, reserve at least one meeting from tuning, and sample corrections and regressions for listening. Include a meeting with overlap and one with a rarely speaking participant. Choose a production setting only if held-out speaker agreement and reading judgments improve without losing source words, timing or editing targets.

## Reproduction

The benchmark input SHA-256 is `ef1a33576f7e59a2c5a2bd0f9a02681e293df1bf901912931d3952f6453051a8`. The reference JSON SHA-256 is `ba324c523500e8688e680d1e539002c9f75ac4f53a46005c13c371c804ece9e3`. The fresh run was `3CCC878B-6E9F-4534-9ADC-BBE458458359`. The worker came from Scribe `0.2612050808.0` (SHA-256 `f4aef2f41f8edb97e501e27eb21db0229fdf53054f618388009e45f1e88e8cc6`), using FluidAudio 0.18.3. All experiments hold the fresh ASR words fixed.

Follow the fresh-run recipe in [benchmark inputs](../../benchmark-files/README.md). To reproduce the recommended paragraph trial, pass `--paragraph-minimum-words=80 --reserve-next-sentence` to the compiled replay and score its output with `quality.py score`. For the diarization sweep, run `ShortTurnBenchmark` on the fresh job’s prepared WAV, pass each variant’s nested `result` to the replay as the diarization document, and compare on the same words and reference. Keep private audio, transcripts and embedding vectors in local storage.
