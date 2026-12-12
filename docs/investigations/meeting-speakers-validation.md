# Recording speaker settings validation

Local macOS Debug build, 12 December 2026. These checks cover the [proposal examples](../proposals/meeting-speakers.md) with synthetic invitations and audio. No deployment, live recording, VoiceOver session or live iCloud, Google or Exchange account was involved.

## Six invited, five speaking

Each row compares Automatic with no participants against maximum six with two calendar matches. Both modes produced the same counts and segment speaker IDs for each input. Neither forced a sixth voice. The hints produced no measured improvement on these inputs.

| Synthetic input | Speakers found, automatic / hinted | Correct names | Incorrect names | Unnamed voices |
| --- | --- | --- | --- | --- |
| Three rounds of five short clips | 5 / 5 | 3 / 3 | 0 / 0 | 2 / 2 |
| One round of the same clips | 4 / 4 | 1 / 1 | 0 / 0 | 4 / 4 |
| One round with Fred replacing Karen | 3 / 3 | 1 / 1 | 0 / 0 | 4 / 4 |
| One round of longer clips | 5 / 5 | 3 / 3 | 1 / 1 | 1 / 1 |

The worker ran local Parakeet v3 and FluidAudio with Scribe's short-turn policy. Samantha, Daniel, Karen and Rishi had signatures from separate speech. Moira was an unenrolled guest. Only Samantha and silent Tessa matched by email. The guest stayed unnamed and Tessa received no turns. In the repeated case Rishi also stayed unnamed. The three rounds replay identical clips, so they supply more audio without independent samples.

Speaker counts come from the final transcript. Names are scored once per actual voice using segment midpoints in known time slots. Any incorrect profile in a voice's slots counts as one error. A split can therefore increase the detected count without increasing the number of people scored. On the long sample, Scribe combined Samantha and Karen under Karen's profile and split Daniel into two speakers. A count of five concealed both errors. Treat names as reviewable, especially on merged turns. These fixtures cannot estimate accuracy on real meetings.

Run each case with local models in `Workers/TranscriptionWorker/models`, macOS system voices and Python 3.

```sh
bash Scripts/test-meeting-speakers.sh distinct
bash Scripts/test-meeting-speakers.sh short
bash Scripts/test-meeting-speakers.sh alternate
bash Scripts/test-meeting-speakers.sh long
```

The distinct case requires five speakers, one consistent ID per voice, at least one correct name and zero wrong names. The other cases probe whether hints change assignments or increase errors. They permit baseline recognition errors. All cases check the guest and silent invitee.

## Recording and retry

- Calendar fixtures use the real local address lookup. Two aliases, a guest and a room yield a maximum of two and one profile. Clearing participants before the lookup returns preserves the clear and still fills the maximum.
- With no calendar result, selecting Sam and three survives Stop, rejected late edits, delayed transcription and a failed stage followed by retry. Scripted worker outputs exercise final assembly and matching. A separate worker crash test uses the helper's deterministic mode and relaunches the coordinator.
- The package harness substitutes a callback for the app's capture and outbox bridge. It reads the saved draft and round-trips the request. Processing tests cover the final mix gate and outbox separately. Legacy drafts and jobs are covered by the existing compatibility tests.
- A successful Transcribe Now used to report unavailability. The host now distinguishes a missing handler from a successful return. A retry now reruns stages whose saved files belong to another run or are missing. This can repeat processing but keeps the original run intact.

## Privacy checks

The test library contains a marker email. Assertions cover the stored draft, encoded request, job, TXT, JSON, Knowledgebase JSON, SRT, and agent handoff file and prompt. Separate local checks inspected worker protocol input, captured test and worker logs, run files and the Swift MCP helper's list and full transcript responses. No marker appeared outside the library in those checks. Worker requests contained neither selected profile IDs nor an exact count. Only the hinted requests contained a maximum. These checks exclude live system logs, remote clients and speech or notes that themselves contain an address.
